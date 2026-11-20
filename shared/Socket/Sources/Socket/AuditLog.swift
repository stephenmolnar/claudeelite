import Foundation

public struct AuditEntry: Codable, Identifiable, Sendable {
    public let id: String
    public let timestamp: Date
    public let action: String
    public let app: String
    public let note: String?
    public var deviceUser: String? = nil
    public var hostname: String? = nil
    public var extra: [String: String]? = nil

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        action: String,
        app: String,
        note: String? = nil,
        deviceUser: String? = NSUserName(),
        hostname: String? = Host.current().localizedName,
        extra: [String: String]? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.app = app
        self.note = note
        self.deviceUser = deviceUser
        self.hostname = hostname
        self.extra = extra
    }
}

@MainActor
public final class AuditLog: ObservableObject {
    @Published public private(set) var entries: [AuditEntry] = []

    private let url: URL
    private let maxEntries: Int

    public init(url: URL, maxEntries: Int = 50_000) {
        self.url = url
        self.maxEntries = maxEntries
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        load()
    }

    public func record(_ action: String, app: String, note: String? = nil, extra: [String: String]? = nil) {
        let e = AuditEntry(
            action: action,
            app: app,
            note: note,
            extra: extra
        )
        entries.insert(e, at: 0)
        if entries.count > maxEntries { entries.removeLast(entries.count - maxEntries) }
        append(e)
    }

    public func reload() { load() }

    private func append(_ e: AuditEntry) {
        guard let data = try? JSONEncoder().encode(e) else { return }
        let line = data + Data([0x0a])
        let path = url.path
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = flock(fd, LOCK_EX)
        defer { _ = flock(fd, LOCK_UN) }
        line.withUnsafeBytes { bytes in
            _ = write(fd, bytes.baseAddress, bytes.count)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return }
        let dec = JSONDecoder()
        var loaded: [AuditEntry] = []
        for line in text.split(separator: "\n") {
            if let d = line.data(using: .utf8),
               let e = try? dec.decode(AuditEntry.self, from: d) {
                loaded.append(e)
            }
        }
        entries = loaded.reversed()
    }
}
