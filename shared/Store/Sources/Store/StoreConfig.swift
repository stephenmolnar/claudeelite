import Foundation

public enum StoreConfig {

    public enum LookupError: Error, CustomStringConvertible {
        case inventoryNotFound
        case bundleNotMapped(String)
        case decodeFailed(String)

        public var description: String {
            switch self {
            case .inventoryNotFound:
                return "Store: inventory.json not found in any candidate location"
            case .bundleNotMapped(let id):
                return "Store: no chproxy_ports entry for bundle id \(id)"
            case .decodeFailed(let m):
                return "Store: inventory decode failed: \(m)"
            }
        }
    }

    public static func chproxyPort(forBundleID bundleID: String) throws -> Int {
        let map = try loadChproxyPorts()
        guard let port = map[bundleID] else {
            throw LookupError.bundleNotMapped(bundleID)
        }
        return port
    }

    public static func chproxyPort(forBundleID bundleID: String, fallback: Int) -> Int {
        (try? chproxyPort(forBundleID: bundleID)) ?? fallback
    }

    public static func loadChproxyPorts() throws -> [String: Int] {
        for url in inventoryCandidates() {
            guard let data = try? Data(contentsOf: url) else { continue }
            do {
                let envelope = try JSONDecoder().decode(Envelope.self, from: data)
                return envelope.chproxy_ports ?? [:]
            } catch {
                throw LookupError.decodeFailed("\(url.path): \(error)")
            }
        }
        throw LookupError.inventoryNotFound
    }

    private struct Envelope: Decodable {
        let chproxy_ports: [String: Int]?
    }

    private static func inventoryCandidates() -> [URL] {
        var out: [URL] = []
        if let env = ProcessInfo.processInfo.environment["VAULT_INVENTORY"], !env.isEmpty {
            out.append(URL(fileURLWithPath: env))
        }
        // shared/Store/Sources/Store/StoreConfig.swift → shared/inventory.json
        out.append(URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("inventory.json"))
        if let res = Bundle.main.url(forResource: "inventory", withExtension: "json") {
            out.append(res)
        }
        if let exe = Bundle.main.executableURL {
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<8 {
                out.append(dir.appendingPathComponent("shared/inventory.json"))
                dir = dir.deletingLastPathComponent()
                if dir.path == "/" { break }
            }
        }
        return out
    }
}
