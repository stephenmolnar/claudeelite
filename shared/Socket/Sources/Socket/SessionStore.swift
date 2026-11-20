import Foundation
import Darwin
import Security

public struct SessionRecord: Sendable {
    public let handle: String
    public let peerAuditToken: [UInt8]
    public let peerBundleID: String
    public let peerCDHash: String
    public let peerPID: Int32
    public let scope: Set<String>
    public let expiresAt: Date

    public init(
        handle: String,
        peerAuditToken: [UInt8],
        peerBundleID: String,
        peerCDHash: String,
        peerPID: Int32,
        scope: Set<String>,
        expiresAt: Date
    ) {
        self.handle = handle
        self.peerAuditToken = peerAuditToken
        self.peerBundleID = peerBundleID
        self.peerCDHash = peerCDHash
        self.peerPID = peerPID
        self.scope = scope
        self.expiresAt = expiresAt
    }

    public func matches(_ peer: PeerVerifier.PeerIdentity) -> Bool {
        peerAuditToken == peer.auditTokenBytes
            && peerBundleID == peer.bundleID
            && peerCDHash == peer.cdHashHex
            && peerPID == peer.pid
    }
}

public final class SessionStore: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: SessionRecord] = [:]
    private let ttl: TimeInterval
    public var onCountChange: ((Int) -> Void)?

    public init(ttl: TimeInterval = 3600) {
        self.ttl = ttl
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    public func create(for peer: PeerVerifier.PeerIdentity, scope: Set<String>) -> String {
        let handle = randomHandle()
        let rec = SessionRecord(
            handle: handle,
            peerAuditToken: peer.auditTokenBytes,
            peerBundleID: peer.bundleID,
            peerCDHash: peer.cdHashHex,
            peerPID: peer.pid,
            scope: scope,
            expiresAt: Date().addingTimeInterval(ttl)
        )
        lock.lock()
        sessions[handle] = rec
        let n = sessions.count
        lock.unlock()
        onCountChange?(n)
        return handle
    }

    public func lookup(handle: String) -> SessionRecord? {
        lock.lock(); defer { lock.unlock() }
        return sessions[handle]
    }

    public func drop(handle: String) {
        lock.lock()
        sessions[handle] = nil
        let n = sessions.count
        lock.unlock()
        onCountChange?(n)
    }

    public func sweepDead() {
        lock.lock()
        let snapshot = sessions
        lock.unlock()
        var toRemove: [String] = []
        for (handle, rec) in snapshot {
            if !isPidAlive(rec.peerPID) || rec.expiresAt < Date() {
                toRemove.append(handle)
            }
        }
        if !toRemove.isEmpty {
            lock.lock()
            for h in toRemove { sessions[h] = nil }
            let n = sessions.count
            lock.unlock()
            onCountChange?(n)
        }
    }

    public static func isPidAlive(_ pid: Int32) -> Bool {
        if pid <= 0 { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func isPidAlive(_ pid: Int32) -> Bool { Self.isPidAlive(pid) }

    private func randomHandle() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
