import Foundation
import Security
import CryptoKit
import CommonCrypto

public enum SecretBundle {
    public static let fileExtension = "vault"
    private static let kdfIterations: Int = 200_000
    private static let saltLen = 16
    private static let keyLen = 32

    public struct Envelope: Codable {
        public let v: Int
        public let kdf: String
        public let iter: Int
        public let salt: String
        public let payload: String
    }

    public struct Item: Codable {
        public let account: String
        public let value: String
        public init(account: String, value: String) {
            self.account = account
            self.value = value
        }
    }

    public enum Error: Swift.Error, LocalizedError {
        case encryptFailed
        case decryptFailed
        case wrongPassphrase
        case unsupportedFormat
        case empty

        public var errorDescription: String? {
            switch self {
            case .encryptFailed: return "Encryption failed."
            case .decryptFailed: return "Decryption failed."
            case .wrongPassphrase: return "Wrong passphrase or corrupted file."
            case .unsupportedFormat: return "Unsupported bundle format."
            case .empty: return "No secrets selected."
            }
        }
    }

    public static func encrypt(items: [Item], passphrase: String) throws -> Data {
        guard !items.isEmpty else { throw Error.empty }
        let plaintext = try JSONEncoder().encode(items)
        var salt = Data(count: saltLen)
        let st = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltLen, $0.baseAddress!) }
        guard st == errSecSuccess else { throw Error.encryptFailed }
        let key = try derive(passphrase: passphrase, salt: salt)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { throw Error.encryptFailed }
        let env = Envelope(
            v: 1, kdf: "pbkdf2-sha256", iter: kdfIterations,
            salt: salt.base64EncodedString(),
            payload: combined.base64EncodedString()
        )
        return try JSONEncoder().encode(env)
    }

    public static func decrypt(data: Data, passphrase: String) throws -> [Item] {
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        guard env.v == 1, env.kdf == "pbkdf2-sha256" else { throw Error.unsupportedFormat }
        guard let salt = Data(base64Encoded: env.salt),
              let combined = Data(base64Encoded: env.payload)
        else { throw Error.unsupportedFormat }
        let key = try derive(passphrase: passphrase, salt: salt, iter: env.iter)
        let box: AES.GCM.SealedBox
        do { box = try AES.GCM.SealedBox(combined: combined) } catch { throw Error.unsupportedFormat }
        let plaintext: Data
        do { plaintext = try AES.GCM.open(box, using: key) } catch { throw Error.wrongPassphrase }
        return try JSONDecoder().decode([Item].self, from: plaintext)
    }

    private static func derive(passphrase: String, salt: Data, iter: Int = kdfIterations) throws -> SymmetricKey {
        let pwd = Array(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: keyLen)
        let result = salt.withUnsafeBytes { saltBytes -> Int32 in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2),
                pwd, pwd.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                UInt32(iter),
                &derived, keyLen
            )
        }
        guard result == kCCSuccess else { throw Error.encryptFailed }
        return SymmetricKey(data: Data(derived))
    }
}
