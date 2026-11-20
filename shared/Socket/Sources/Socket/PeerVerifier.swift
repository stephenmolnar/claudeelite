import Foundation
import Darwin
import Security

public enum PeerVerifier {

    public struct PeerIdentity: Equatable, Sendable {
        public let bundleID: String
        public let teamID: String
        public let cdHashHex: String
        public let pid: Int32
        public let auditTokenBytes: [UInt8]

        public init(bundleID: String, teamID: String, cdHashHex: String, pid: Int32, auditTokenBytes: [UInt8]) {
            self.bundleID = bundleID
            self.teamID = teamID
            self.cdHashHex = cdHashHex
            self.pid = pid
            self.auditTokenBytes = auditTokenBytes
        }
    }

    public enum VerifyError: Error {
        case socketOption(errno: Int32)
        case secCodeUnavailable(OSStatus)
        case secCodeInvalid(OSStatus, String)
        case bundleNotAllowed(String)
        case bundleMismatch(String)
        case requirementInvalid(OSStatus)
        case noTeamID
    }

    private static let SOL_LOCAL: Int32 = 0
    private static let LOCAL_PEERTOKEN: Int32 = 6

    /// Verify the peer on `fd` is signed by `teamID` and has a bundle ID in
    /// `allowedBundleIDs`. Returns the verified identity. Used by servers
    /// to vet incoming clients.
    ///
    /// `requirementOverrides` maps a bundle ID to a full designated-requirement
    /// string to use instead of the team-anchored default — e.g. a pinned
    /// self-signed leaf certificate hash for an app not signed with the team's
    /// Developer ID. Bundles with an override skip the team-id check.
    public static func verifyClient(fd: Int32, allowedBundleIDs: Set<String>, teamID: String,
                                    requirementOverrides: [String: String] = [:]) throws -> PeerIdentity {
        let token = try peerAuditToken(fd: fd)
        let pid = Self.pid(from: token)
        let code = try secCode(forAuditToken: token)
        let info = try signingInfo(of: code)

        // Prefer the codesign CD identifier (set via `--identifier` at sign
        // time) over the parent bundle's CFBundleIdentifier. Bare Mach-O
        // helpers signed alongside a .app inherit the parent's
        // CFBundleIdentifier but carry their own CD identifier — using the
        // parent's id here would either grant them too much scope or fail
        // the designated-requirement check below. Same rationale as
        // verifyServer.
        let cdIdent = (info[kSecCodeInfoIdentifier as String] as? String) ?? ""
        let plistID: String = {
            if let plist = info[kSecCodeInfoPList as String] as? [String: Any],
               let cf = plist["CFBundleIdentifier"] as? String { return cf }
            return ""
        }()
        let bundleID: String
        if !cdIdent.isEmpty {
            bundleID = cdIdent
        } else if !plistID.isEmpty {
            bundleID = plistID
        } else {
            throw VerifyError.secCodeInvalid(errSecCSBadResource, "missing CFBundleIdentifier and CD identifier")
        }

        guard allowedBundleIDs.contains(bundleID) else {
            throw VerifyError.bundleNotAllowed(bundleID)
        }

        let override = requirementOverrides[bundleID]
        let reqString = override
            ?? "identifier \"\(bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \(teamID)"
        var req: SecRequirement?
        let rc = SecRequirementCreateWithString(reqString as CFString, [], &req)
        guard rc == errSecSuccess, let req else {
            throw VerifyError.requirementInvalid(rc)
        }
        let st = SecCodeCheckValidity(code, [], req)
        guard st == errSecSuccess else {
            throw VerifyError.secCodeInvalid(st, "designated requirement failed for \(bundleID)")
        }

        let cdHashHex: String = {
            if let cdh = info[kSecCodeInfoUnique as String] as? Data {
                return cdh.map { String(format: "%02x", $0) }.joined()
            }
            return ""
        }()

        let actualTeam = (info[kSecCodeInfoTeamIdentifier as String] as? String) ?? ""
        guard override != nil || actualTeam == teamID else {
            throw VerifyError.secCodeInvalid(errSecCSReqFailed, "team id mismatch: expected \(teamID), got \(actualTeam)")
        }

        var tBytes = [UInt8](repeating: 0, count: MemoryLayout<audit_token_t>.size)
        var t = token
        withUnsafeBytes(of: &t) { src in
            tBytes.withUnsafeMutableBufferPointer { dst in
                _ = src.copyBytes(to: dst)
            }
        }

        return PeerIdentity(
            bundleID: bundleID,
            teamID: actualTeam,
            cdHashHex: cdHashHex,
            pid: pid,
            auditTokenBytes: tBytes
        )
    }

    /// Verify the peer on `fd` is the expected server. Used by clients before
    /// sending any request, defeating the "rogue process bound the socket
    /// first" attack.
    public static func verifyServer(fd: Int32, expectedBundleID: String, teamID: String) throws -> String {
        let token = try peerAuditToken(fd: fd)
        let code = try secCode(forAuditToken: token)
        let info = try signingInfo(of: code)
        // Prefer the codesign CD identifier (set via `--identifier` at sign
        // time) over the bundle's CFBundleIdentifier. Reasons:
        //   1. Bare Mach-Os next to a .app have no Info.plist at all.
        //   2. Sub-bundles (Contents/Library/vaultd.app) have their own
        //      Info.plist with a different CFBundleIdentifier, but we sign
        //      the daemon binary with --identifier=com.stephen.vault so it
        //      matches the contract clients expect.
        //   3. CFBundleIdentifier is mutable metadata; CD identifier is
        //      sealed by the signature and what code-signing actually
        //      authenticates against the designated requirement.
        let bundleID: String = {
            if let cd = info[kSecCodeInfoIdentifier as String] as? String, !cd.isEmpty {
                return cd
            }
            if let plist = info[kSecCodeInfoPList as String] as? [String: Any],
               let cf = plist["CFBundleIdentifier"] as? String, !cf.isEmpty {
                return cf
            }
            return ""
        }()
        guard !bundleID.isEmpty else {
            throw VerifyError.secCodeInvalid(errSecCSBadResource, "missing CFBundleIdentifier and CD identifier")
        }
        guard bundleID == expectedBundleID else {
            throw VerifyError.bundleMismatch("expected \(expectedBundleID), got \(bundleID)")
        }
        let reqString = "identifier \"\(bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \(teamID)"
        var req: SecRequirement?
        let rc = SecRequirementCreateWithString(reqString as CFString, [], &req)
        guard rc == errSecSuccess, let req else {
            throw VerifyError.requirementInvalid(rc)
        }
        let st = SecCodeCheckValidity(code, [], req)
        guard st == errSecSuccess else {
            throw VerifyError.secCodeInvalid(st, "designated requirement validation failed")
        }
        return bundleID
    }

    private static func peerAuditToken(fd: Int32) throws -> audit_token_t {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        let rc = withUnsafeMutablePointer(to: &token) { ptr in
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, ptr, &len)
        }
        guard rc == 0, len == socklen_t(MemoryLayout<audit_token_t>.size) else {
            throw VerifyError.socketOption(errno: errno)
        }
        return token
    }

    private static func pid(from token: audit_token_t) -> Int32 {
        var t = token
        return withUnsafePointer(to: &t) { ptr in
            ptr.withMemoryRebound(to: UInt32.self, capacity: 8) { Int32(bitPattern: $0[5]) }
        }
    }

    private static func secCode(forAuditToken token: audit_token_t) throws -> SecCode {
        var t = token
        let tokenData = Data(bytes: &t, count: MemoryLayout<audit_token_t>.size)
        let attrs: [String: Any] = [
            kSecGuestAttributeAudit as String: tokenData
        ]
        var code: SecCode?
        let st = SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &code)
        guard st == errSecSuccess, let code else {
            throw VerifyError.secCodeUnavailable(st)
        }
        return code
    }

    private static func signingInfo(of code: SecCode) throws -> [String: Any] {
        var info: CFDictionary?
        let st = SecCodeCopySigningInformation(
            code as! SecStaticCode,
            SecCSFlags(rawValue: kSecCSDynamicInformation | kSecCSSigningInformation),
            &info
        )
        guard st == errSecSuccess, let dict = info as? [String: Any] else {
            throw VerifyError.secCodeInvalid(st, "could not read signing info")
        }
        return dict
    }
}
