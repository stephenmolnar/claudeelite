import Foundation
import Darwin

public struct SocketServerConfig: Sendable {
    public let socketPath: String
    public let teamID: String
    public let rateLimitPerMinute: Int
    public let sessionTTL: TimeInterval
    public let allowedBundleIDsProvider: @Sendable () -> Set<String>
    /// Per-bundle designated-requirement overrides (see PeerVerifier.verifyClient).
    public let requirementOverridesProvider: @Sendable () -> [String: String]

    public init(
        socketPath: String,
        teamID: String,
        rateLimitPerMinute: Int = 600,
        sessionTTL: TimeInterval = 3600,
        allowedBundleIDsProvider: @escaping @Sendable () -> Set<String>,
        requirementOverridesProvider: @escaping @Sendable () -> [String: String] = { [:] }
    ) {
        self.socketPath = socketPath
        self.teamID = teamID
        self.rateLimitPerMinute = rateLimitPerMinute
        self.sessionTTL = sessionTTL
        self.allowedBundleIDsProvider = allowedBundleIDsProvider
        self.requirementOverridesProvider = requirementOverridesProvider
    }
}

public typealias SocketServerHandler = @Sendable (Wire.Request, PeerVerifier.PeerIdentity, SessionStore) -> Wire.Response

public enum BindError: Error {
    case socketCreate(errno: Int32)
    case bind(errno: Int32)
    case listen(errno: Int32)
    case socketChmod(errno: Int32)
    case staleSocketRemove(errno: Int32)
}

@MainActor
public final class SocketServer: ObservableObject {

    @Published public private(set) var isRunning = false
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var requestCount: Int = 0
    @Published public private(set) var rejectionCount: Int = 0
    @Published public private(set) var sessionCount: Int = 0
    @Published public private(set) var managedByDaemon: Bool = false

    public let sessions: SessionStore
    public nonisolated let config: SocketServerConfig

    private var listenFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "socket.accept", qos: .userInitiated)
    private let workerQueue = DispatchQueue(label: "socket.worker", qos: .userInitiated, attributes: .concurrent)
    nonisolated(unsafe) private var livenessTimer: DispatchSourceTimer?
    nonisolated(unsafe) private var handler: SocketServerHandler?

    nonisolated(unsafe) private var rateBuckets: [String: [Date]] = [:]
    private let rateLock = NSLock()

    public init(config: SocketServerConfig) {
        self.config = config
        self.sessions = SessionStore(ttl: config.sessionTTL)
        self.sessions.onCountChange = { [weak self] n in
            DispatchQueue.main.async { self?.sessionCount = n }
        }
    }

    public func start(daemonMode: Bool, handler: @escaping SocketServerHandler) {
        self.handler = handler
        do {
            try bindAndListen(removeStaleSocket: daemonMode)
            isRunning = true
            lastError = nil
            managedByDaemon = false
            acceptQueue.async { [weak self] in self?.acceptLoop() }
            startLivenessSweeper()
        } catch BindError.bind(let e) where e == EADDRINUSE && !daemonMode {
            isRunning = false
            managedByDaemon = true
            lastError = nil
        } catch {
            self.lastError = "socket bind failed: \(error)"
        }
    }

    public func stop() {
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        if !managedByDaemon { unlink(config.socketPath) }
        isRunning = false
    }

    private func startLivenessSweeper() {
        livenessTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: workerQueue)
        t.schedule(deadline: .now() + 30, repeating: 30)
        let store = sessions
        t.setEventHandler { store.sweepDead() }
        t.resume()
        livenessTimer = t
    }

    private func bindAndListen(removeStaleSocket: Bool) throws {
        let path = config.socketPath
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o700)

        if removeStaleSocket && FileManager.default.fileExists(atPath: path) {
            if unlink(path) != 0 {
                throw BindError.staleSocketRemove(errno: errno)
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BindError.socketCreate(errno: errno) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8) + [0]
        precondition(pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path),
                     "socket path too long")
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in pathBytes.enumerated() {
                dst.storeBytes(of: Int8(bitPattern: b), toByteOffset: i, as: Int8.self)
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, len)
            }
        }
        guard bindRC == 0 else {
            let e = errno; close(fd)
            throw BindError.bind(errno: e)
        }
        guard chmod(path, 0o600) == 0 else {
            let e = errno; close(fd); unlink(path)
            throw BindError.socketChmod(errno: e)
        }
        guard listen(fd, 16) == 0 else {
            let e = errno; close(fd); unlink(path)
            throw BindError.listen(errno: e)
        }
        self.listenFD = fd
    }

    nonisolated private func acceptLoop() {
        while true {
            let listenFDLocal: Int32 = DispatchQueue.main.sync { self.listenFD }
            if listenFDLocal < 0 { return }
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFDLocal, sa, &len)
                }
            }
            if cfd < 0 {
                if errno == EBADF { return }
                continue
            }
            workerQueue.async { [weak self] in self?.handle(connection: cfd) }
        }
    }

    nonisolated private func handle(connection fd: Int32) {
        defer { close(fd) }

        guard let line = readLine(fd: fd, maxBytes: 64 * 1024) else {
            sendResponse(fd: fd, response: .errored("malformed", code: Wire.ErrorCode.malformedRequest, requestID: ""))
            return
        }

        let request: Wire.Request
        do {
            request = try JSONDecoder().decode(Wire.Request.self, from: line)
        } catch {
            sendResponse(fd: fd, response: .errored("invalid JSON: \(error)", code: Wire.ErrorCode.malformedRequest, requestID: ""))
            return
        }

        let allowed = config.allowedBundleIDsProvider()
        let teamID = config.teamID

        let peer: PeerVerifier.PeerIdentity
        do {
            peer = try PeerVerifier.verifyClient(fd: fd, allowedBundleIDs: allowed, teamID: teamID,
                                                 requirementOverrides: config.requirementOverridesProvider())
        } catch PeerVerifier.VerifyError.bundleNotAllowed(let id) {
            DispatchQueue.main.async { self.rejectionCount += 1 }
            sendResponse(fd: fd, response: .errored("bundle not allowlisted: \(id)", code: Wire.ErrorCode.bundleNotAllowed, requestID: request.request_id))
            return
        } catch {
            DispatchQueue.main.async { self.rejectionCount += 1 }
            sendResponse(fd: fd, response: .errored("peer verification failed: \(error)", code: Wire.ErrorCode.signatureInvalid, requestID: request.request_id))
            return
        }

        guard withinRateLimit(bundleID: peer.bundleID) else {
            sendResponse(fd: fd, response: .errored("rate limit exceeded", code: Wire.ErrorCode.rateLimited, requestID: request.request_id))
            return
        }

        guard let handler = self.handler else {
            sendResponse(fd: fd, response: .errored("server not initialised", code: Wire.ErrorCode.internalError, requestID: request.request_id))
            return
        }

        let response = handler(request, peer, sessions)
        sendResponse(fd: fd, response: response)

        DispatchQueue.main.async { self.requestCount += 1 }
    }

    nonisolated private func withinRateLimit(bundleID: String) -> Bool {
        let now = Date()
        let cutoff = now.addingTimeInterval(-60)
        let limit = config.rateLimitPerMinute
        rateLock.lock(); defer { rateLock.unlock() }
        var bucket = rateBuckets[bundleID] ?? []
        bucket.removeAll { $0 < cutoff }
        if bucket.count >= limit { rateBuckets[bundleID] = bucket; return false }
        bucket.append(now)
        rateBuckets[bundleID] = bucket
        return true
    }

    nonisolated private func sendResponse(fd: Int32, response: Wire.Response) {
        var data: Data
        do {
            data = try JSONEncoder().encode(response)
        } catch {
            data = Data("{\"ok\":false,\"error\":\"encode failed\"}".utf8)
        }
        data.append(0x0A)
        data.withUnsafeBytes { bytes -> Void in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 { return }
                sent += n
            }
        }
    }

    nonisolated private func readLine(fd: Int32, maxBytes: Int) -> Data? {
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while out.count < maxBytes {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return out.isEmpty ? nil : out }
            out.append(contentsOf: chunk.prefix(n))
            if let nl = out.firstIndex(of: 0x0A) {
                return out.prefix(nl + 1)
            }
        }
        return nil
    }
}
