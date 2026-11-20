import Foundation

/// Vault op-level wire payload definitions. The transport-level envelope
/// (op/request_id/session/payload/error) lives in Socket.Wire — this file
/// only describes the JSON blobs that go inside `payload` for vault ops.
public enum VaultWire {

    public enum Op {
        public static let enroll = "enroll"
        public static let get    = "get"
        public static let health = "health"
    }

    public struct HealthResponse: Codable, Sendable {
        public let keychain_visible: Int
        public init(keychain_visible: Int) { self.keychain_visible = keychain_visible }
    }

    public struct EnrollRequest: Codable, Sendable {
        public init() {}
    }

    public struct EnrollResponse: Codable, Sendable {
        public let scope: [String]
        public let bundle_id: String
        public init(scope: [String], bundle_id: String) {
            self.scope = scope; self.bundle_id = bundle_id
        }
    }

    public struct GetRequest: Codable, Sendable {
        public let key: String
        public init(key: String) { self.key = key }
    }

    public struct GetResponse: Codable, Sendable {
        public let value: String
        public init(value: String) { self.value = value }
    }

    public static var socketPath: String {
        "\(NSHomeDirectory())/Library/Application Support/Vault/secrets.sock"
    }

    public static let expectedServerBundleID = "com.stephen.vault"
}
