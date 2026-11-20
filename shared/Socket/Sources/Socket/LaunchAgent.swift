import Foundation

public struct LaunchAgent: Sendable {
    public let label: String
    public let executablePath: String
    public let logDir: String
    public let keepAlive: Bool
    public let runAtLoad: Bool
    public let throttleInterval: Int
    public let environment: [String: String]
    public let workingDirectory: String?

    public init(
        label: String,
        executablePath: String,
        logDir: String,
        keepAlive: Bool = true,
        runAtLoad: Bool = true,
        throttleInterval: Int = 5,
        environment: [String: String] = [:],
        workingDirectory: String? = nil
    ) {
        self.label = label
        self.executablePath = executablePath
        self.logDir = logDir
        self.keepAlive = keepAlive
        self.runAtLoad = runAtLoad
        self.throttleInterval = throttleInterval
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    public func renderPlist() -> String {
        var envEntries = ""
        for (k, v) in environment {
            envEntries += "    <key>\(escape(k))</key>\n    <string>\(escape(v))</string>\n"
        }
        let envBlock = environment.isEmpty ? "" : """

          <key>EnvironmentVariables</key>
          <dict>
        \(envEntries)  </dict>
        """
        let wdBlock = workingDirectory.map { """

          <key>WorkingDirectory</key>
          <string>\(escape($0))</string>
        """ } ?? ""

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key>
          <string>\(escape(label))</string>

          <key>ProgramArguments</key>
          <array>
            <string>\(escape(executablePath))</string>
          </array>

          <key>RunAtLoad</key>
          <\(runAtLoad ? "true" : "false")/>

          <key>KeepAlive</key>
          <\(keepAlive ? "true" : "false")/>

          <key>ThrottleInterval</key>
          <integer>\(throttleInterval)</integer>

          <key>ProcessType</key>
          <string>Interactive</string>

          <key>StandardOutPath</key>
          <string>\(escape(logDir))/\(escape(label)).log</string>

          <key>StandardErrorPath</key>
          <string>\(escape(logDir))/\(escape(label)).err</string>\(wdBlock)\(envBlock)
        </dict>
        </plist>
        """
    }

    /// Render the plist to ~/Library/LaunchAgents/<label>.plist, ensure
    /// log dir exists, then `launchctl bootout` (idempotent) and
    /// `launchctl bootstrap` + `kickstart`.
    @discardableResult
    public func install() throws -> URL {
        let home = NSHomeDirectory()
        let plistURL = URL(fileURLWithPath: "\(home)/Library/LaunchAgents/\(label).plist")
        try FileManager.default.createDirectory(
            at: plistURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: logDir,
            withIntermediateDirectories: true
        )
        try renderPlist().write(to: plistURL, atomically: true, encoding: .utf8)

        let uid = getuid()
        let domain = "gui/\(uid)"
        _ = run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        let b = run("/bin/launchctl", ["bootstrap", domain, plistURL.path])
        if b.exit != 0 {
            throw NSError(
                domain: "Socket.LaunchAgent",
                code: Int(b.exit),
                userInfo: [NSLocalizedDescriptionKey: "launchctl bootstrap failed: \(b.stderr)"]
            )
        }
        _ = run("/bin/launchctl", ["kickstart", "\(domain)/\(label)"])
        return plistURL
    }

    public func uninstall() {
        let home = NSHomeDirectory()
        let plistPath = "\(home)/Library/LaunchAgents/\(label).plist"
        let uid = getuid()
        let domain = "gui/\(uid)"
        _ = run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(atPath: plistPath)
    }

    private func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func run(_ path: String, _ args: [String]) -> (exit: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let outPipe = Pipe(); let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try p.run() } catch { return (-1, "", "\(error)") }
        p.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            p.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
