import Foundation
import Darwin

public enum SocketClientError: Error {
    case connectFailed(errno: Int32)
    case sendFailed(errno: Int32)
    case recvFailed(errno: Int32)
    case decodeFailed(String)
    case peerVerificationFailed(String)
}

public struct SocketClientConfig: Sendable {
    public let socketPath: String
    public let expectedServerBundleID: String
    public let teamID: String

    public init(socketPath: String, expectedServerBundleID: String, teamID: String) {
        self.socketPath = socketPath
        self.expectedServerBundleID = expectedServerBundleID
        self.teamID = teamID
    }
}

/// Synchronous Unix-domain-socket client. One request per connect: open,
/// verify peer, send JSON line, read JSON line, close. Server identity is
/// verified before any payload is sent.
public enum SocketClient {

    public static func connectVerified(_ config: SocketClientConfig) throws -> (fd: Int32, serverBundleID: String) {
        let path = config.socketPath
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketClientError.connectFailed(errno: errno) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8) + [0]
        precondition(pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path),
                     "socket path too long for sockaddr_un")
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, b) in pathBytes.enumerated() {
                dst.storeBytes(of: Int8(bitPattern: b), toByteOffset: i, as: Int8.self)
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len)
            }
        }
        guard rc == 0 else {
            let err = errno
            close(fd)
            throw SocketClientError.connectFailed(errno: err)
        }

        do {
            let bundleID = try PeerVerifier.verifyServer(
                fd: fd,
                expectedBundleID: config.expectedServerBundleID,
                teamID: config.teamID
            )
            return (fd, bundleID)
        } catch {
            close(fd)
            throw SocketClientError.peerVerificationFailed("\(error)")
        }
    }

    public static func send(_ request: Wire.Request, config: SocketClientConfig) throws -> Wire.Response {
        let (fd, _) = try connectVerified(config)
        defer { close(fd) }

        let encoder = JSONEncoder()
        var line = try encoder.encode(request)
        line.append(0x0A)

        try line.withUnsafeBytes { bytes -> Void in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 { throw SocketClientError.sendFailed(errno: errno) }
                sent += n
            }
        }

        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 { throw SocketClientError.recvFailed(errno: errno) }
            if n == 0 { break }
            buf.append(contentsOf: chunk.prefix(n))
            if let nlIdx = buf.firstIndex(of: 0x0A) {
                buf = buf.prefix(nlIdx + 1)
                break
            }
        }

        let decoder = JSONDecoder()
        do {
            return try decoder.decode(Wire.Response.self, from: buf)
        } catch {
            throw SocketClientError.decodeFailed("\(error)")
        }
    }
}
