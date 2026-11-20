import Foundation
import Observation

public struct ChproxyConfig: Sendable {
    public let appName: String
    public let database: String
    public let host: String
    public let listenPort: Int
    public let walDir: String
    public let logPath: String
    public let binaryPath: String
    public let clickhouseURL: String
    public let walMaxGB: Int
    public let flushIntervalMs: Int
    public let flushSizeMB: Int
    public let admissionMaxMemoryMB: Int

    public init(appName: String,
                database: String,
                host: String = "127.0.0.1",
                listenPort: Int,
                walDir: String,
                logPath: String,
                binaryPath: String,
                clickhouseURL: String = "http://127.0.0.1:8123",
                walMaxGB: Int = 5,
                flushIntervalMs: Int = 500,
                flushSizeMB: Int = 8,
                admissionMaxMemoryMB: Int = 512) {
        self.appName = appName
        self.database = database
        self.host = host
        self.listenPort = listenPort
        self.walDir = walDir
        self.logPath = logPath
        self.binaryPath = binaryPath
        self.clickhouseURL = clickhouseURL
        self.walMaxGB = walMaxGB
        self.flushIntervalMs = flushIntervalMs
        self.flushSizeMB = flushSizeMB
        self.admissionMaxMemoryMB = admissionMaxMemoryMB
    }
}

@MainActor
@Observable
public final class ChproxyManager {

    public enum Status: String, Sendable {
        case stopped, starting, running, restarting, missingBinary, port_busy
    }

    public let config: ChproxyConfig

    public private(set) var pid: Int32 = 0
    public private(set) var status: Status = .stopped
    public private(set) var lastError: String?
    public private(set) var startedAt: Date?

    private var process: Process?
    private var watchdog: Task<Void, Never>?

    public init(config: ChproxyConfig) {
        self.config = config
        try? FileManager.default.createDirectory(atPath: config.walDir, withIntermediateDirectories: true)
        let logDir = (config.logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    }

    public var insertURL: URL { URL(string: "http://\(config.host):\(config.listenPort)/")! }
    public var statsURL: URL  { URL(string: "http://\(config.host):\(config.listenPort)/stats")! }
    public var healthURL: URL { URL(string: "http://\(config.host):\(config.listenPort)/health")! }
    public var readyURL: URL  { URL(string: "http://\(config.host):\(config.listenPort)/ready")! }

    public func start() async {
        guard status != .running, status != .starting else { return }
        status = .starting

        guard FileManager.default.fileExists(atPath: config.binaryPath) else {
            status = .missingBinary
            lastError = "chproxy binary not found at \(config.binaryPath). Build the helper crate and bundle it next to the parent app's main executable."
            return
        }

        if await isPortBusy(config.listenPort) {
            killStaleListenersOnPort(config.listenPort)
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        let argsList = [
            shellQuote(config.binaryPath),
            "--listen \(config.host):\(config.listenPort)",
            "--clickhouse \(config.clickhouseURL)",
            "--database \(config.database)",
            "--wal-dir \(shellQuote(config.walDir))",
            "--wal-max-gb \(config.walMaxGB)",
            "--flush-interval-ms \(config.flushIntervalMs)",
            "--flush-size-mb \(config.flushSizeMB)",
            "--admission-max-memory-mb \(config.admissionMaxMemoryMB)",
        ].joined(separator: " ")
        let cmd = "nohup \(argsList) > \(shellQuote(config.logPath)) 2>&1 < /dev/null &"
        proc.arguments = ["-c", cmd]

        do {
            try proc.run()
            self.process = proc
            self.startedAt = Date()
            self.status = .running
            self.lastError = nil

            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                let port = self.config.listenPort
                let realPid = await self.findListenerPid(on: port)
                await MainActor.run { self.pid = realPid }
            }

            watchdog?.cancel()
            watchdog = Task { [weak self] in
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    let alive = await self?.healthOK() ?? false
                    if alive {
                        consecutiveFailures = 0
                    } else {
                        consecutiveFailures += 1
                        if consecutiveFailures >= 3 {
                            await MainActor.run {
                                guard let self else { return }
                                if self.status != .stopped {
                                    self.status = .restarting
                                    self.lastError = "chproxy unresponsive; restarting"
                                }
                            }
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            await self?.start()
                            return
                        }
                    }
                }
            }
        } catch {
            status = .stopped
            lastError = error.localizedDescription
        }
    }

    public func stop() {
        watchdog?.cancel(); watchdog = nil
        if pid > 0 { kill(pid, SIGTERM) }
        process = nil
        pid = 0
        status = .stopped
    }

    private func healthOK() async -> Bool {
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200...599).contains(http.statusCode)
    }

    private func findListenerPid(on port: Int) async -> Int32 {
        let lsof = Process()
        lsof.launchPath = "/usr/sbin/lsof"
        lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        try? lsof.run()
        lsof.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                         encoding: .utf8) ?? ""
        return Int32(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private func killStaleListenersOnPort(_ port: Int) {
        guard port == config.listenPort else { return }
        let lsof = Process()
        lsof.launchPath = "/usr/sbin/lsof"
        lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        try? lsof.run()
        lsof.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                         encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") {
            if let pid = Int32(line) {
                kill(pid, SIGTERM)
            }
        }
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func isPortBusy(_ port: Int) async -> Bool {
        var req = URLRequest(url: URL(string: "http://\(config.host):\(port)/health")!,
                             timeoutInterval: 0.5)
        req.httpMethod = "GET"
        return (try? await URLSession.shared.data(for: req).0.count) != nil
    }
}
