import Foundation
import Socket
import Combine

public struct AuditEntry: Codable, Identifiable, Sendable {
    public let id: String
    public let timestamp: Date
    public let action: String
    public let account: String
    public let app: String
    public let note: String?
    public var deviceUser: String? = nil
    public var hostname: String? = nil

    init(_ base: Socket.AuditEntry) {
        self.id = base.id
        self.timestamp = base.timestamp
        self.action = base.action
        self.app = base.app
        self.note = base.note
        self.deviceUser = base.deviceUser
        self.hostname = base.hostname
        self.account = base.extra?["account"] ?? ""
    }
}

@MainActor
public final class AuditLog: ObservableObject {
    public static let shared = AuditLog()
    /// Set only by `Vault --demo`, before `shared` is first used.
    public static var demoDirectory: URL?
    @Published public private(set) var entries: [AuditEntry] = []

    private let inner: Socket.AuditLog
    private var cancellable: AnyCancellable?

    public init() {
        let base = Self.demoDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Vault", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("audit.jsonl")
        self.inner = Socket.AuditLog(url: url)
        self.entries = inner.entries.map(AuditEntry.init)
        self.cancellable = inner.$entries.sink { [weak self] new in
            self?.entries = new.map(AuditEntry.init)
        }
    }

    public func record(_ action: String, account: String, app: String = "Vault", note: String? = nil) {
        guard Self.demoDirectory == nil else { return }
        var extra: [String: String]? = nil
        if !account.isEmpty {
            extra = ["account": account]
        }
        inner.record(action, app: app, note: note, extra: extra)
    }

    public func reload() { inner.reload() }

    public func exportCSV() -> String {
        var out = "timestamp,action,account,app,user,host,note\n"
        let f = ISO8601DateFormatter()
        for e in entries.reversed() {
            let note = (e.note ?? "").replacingOccurrences(of: ",", with: ";")
            out += "\(f.string(from: e.timestamp)),\(e.action),\(e.account),\(e.app),\(e.deviceUser ?? ""),\(e.hostname ?? ""),\(note)\n"
        }
        return out
    }

    public var totalReads: Int   { entries.filter { $0.action == "read" }.count }
    public var totalWrites: Int  { entries.filter { $0.action == "write" || $0.action == "rotate" }.count }
    public var totalCopies: Int  { entries.filter { $0.action == "copy" }.count }
    public var lastAccessed: Date? { entries.first?.timestamp }

    public func accessCount(for account: String) -> Int {
        entries.filter { $0.account == account }.count
    }
    public func lastAccess(for account: String) -> Date? {
        entries.first(where: { $0.account == account })?.timestamp
    }
}
