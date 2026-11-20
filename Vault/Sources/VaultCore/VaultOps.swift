import Foundation
import Socket

/// Vault-specific dispatch atop Socket's generic op envelope. Decodes the
/// `payload: Data?` of an Socket.Wire.Request into VaultWire.GetRequest
/// or VaultWire.EnrollRequest, runs the corresponding handler, and re-encodes
/// the response payload.
public enum VaultOps {

    public static func handle(
        request: Socket.Wire.Request,
        peer: Socket.PeerVerifier.PeerIdentity,
        sessions: Socket.SessionStore,
        inventoryProvider: () -> Inventory?
    ) -> Socket.Wire.Response {

        guard let inv = inventoryProvider() else {
            return .errored("server not initialised", code: Socket.Wire.ErrorCode.internalError, requestID: request.request_id)
        }

        switch request.op {
        case VaultWire.Op.enroll:
            return handleEnroll(request: request, peer: peer, sessions: sessions, inventory: inv)
        case VaultWire.Op.get:
            return handleGet(request: request, peer: peer, sessions: sessions, inventory: inv)
        case VaultWire.Op.health:
            return handleHealth(request: request)
        case let op where scanFamilyOps.contains(op):
            return handleScanFamily(request: request, peer: peer, sessions: sessions, inventory: inv)
        default:
            return .errored("unknown op: \(request.op)", code: Socket.Wire.ErrorCode.malformedRequest, requestID: request.request_id)
        }
    }

    private static func handleHealth(request: Socket.Wire.Request) -> Socket.Wire.Response {
        let count = KeychainStore.allAccounts().count
        let payload = VaultWire.HealthResponse(keychain_visible: count)
        let data: Data
        do { data = try JSONEncoder().encode(payload) }
        catch { return .errored("encode failed: \(error)", code: Socket.Wire.ErrorCode.internalError, requestID: request.request_id) }
        return Socket.Wire.Response(ok: true, request_id: request.request_id, payload: data)
    }

    private static func handleEnroll(
        request: Socket.Wire.Request,
        peer: Socket.PeerVerifier.PeerIdentity,
        sessions: Socket.SessionStore,
        inventory inv: Inventory
    ) -> Socket.Wire.Response {
        guard let app = inv.app(forBundleID: peer.bundleID) else {
            return .errored("bundle missing inventory entry", code: Socket.Wire.ErrorCode.bundleNotAllowed, requestID: request.request_id)
        }

        let handle = sessions.create(for: peer, scope: Set(app.scope))

        audit("enroll", account: "", app: peer.bundleID, note: "scope=\(app.scope.count)")

        let payload = VaultWire.EnrollResponse(scope: app.scope, bundle_id: peer.bundleID)
        let data: Data
        do { data = try JSONEncoder().encode(payload) }
        catch { return .errored("encode failed: \(error)", code: Socket.Wire.ErrorCode.internalError, requestID: request.request_id) }

        return Socket.Wire.Response(
            ok: true,
            request_id: request.request_id,
            session: handle,
            payload: data
        )
    }

    private static func handleGet(
        request: Socket.Wire.Request,
        peer: Socket.PeerVerifier.PeerIdentity,
        sessions: Socket.SessionStore,
        inventory inv: Inventory
    ) -> Socket.Wire.Response {
        guard let session = request.session, !session.isEmpty else {
            return .errored("missing session", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: request.request_id)
        }
        guard let payloadData = request.payload else {
            return .errored("missing payload", code: Socket.Wire.ErrorCode.malformedRequest, requestID: request.request_id)
        }
        let getReq: VaultWire.GetRequest
        do { getReq = try JSONDecoder().decode(VaultWire.GetRequest.self, from: payloadData) }
        catch {
            return .errored("invalid get payload: \(error)", code: Socket.Wire.ErrorCode.malformedRequest, requestID: request.request_id)
        }
        let key = getReq.key
        guard !key.isEmpty else {
            return .errored("missing key", code: Socket.Wire.ErrorCode.malformedRequest, requestID: request.request_id)
        }

        guard let record = sessions.lookup(handle: session) else {
            return .errored("session not found", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: request.request_id)
        }

        if !Socket.SessionStore.isPidAlive(record.peerPID) {
            sessions.drop(handle: session)
            audit("reject-peer-dead", account: key, app: peer.bundleID, note: "pid \(record.peerPID) no longer alive")
            return .errored("peer process no longer alive", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: request.request_id)
        }

        if !record.matches(peer) {
            sessions.drop(handle: session)
            audit("reject-rebind", account: key, app: peer.bundleID, note: "session bound to different peer fingerprint")
            return .errored("session peer fingerprint mismatch", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: request.request_id)
        }

        if record.expiresAt < Date() {
            sessions.drop(handle: session)
            return .errored("session expired", code: Socket.Wire.ErrorCode.sessionInvalid, requestID: request.request_id)
        }

        guard record.scope.contains(key) else {
            audit("reject-scope", account: key, app: peer.bundleID, note: "out of scope")
            return .errored("key out of scope: \(key)", code: Socket.Wire.ErrorCode.outOfScope, requestID: request.request_id)
        }

        guard let value = KeychainStore.read(account: key), !value.isEmpty else {
            audit("read-miss", account: key, app: peer.bundleID)
            return .errored("key not set in keychain: \(key)", code: Socket.Wire.ErrorCode.keyNotFound, requestID: request.request_id)
        }

        audit("read", account: key, app: peer.bundleID, note: "request_id=\(request.request_id)")

        let payload = VaultWire.GetResponse(value: value)
        let data: Data
        do { data = try JSONEncoder().encode(payload) }
        catch { return .errored("encode failed: \(error)", code: Socket.Wire.ErrorCode.internalError, requestID: request.request_id) }

        return Socket.Wire.Response(
            ok: true,
            request_id: request.request_id,
            payload: data
        )
    }

    static func audit(_ action: String, account: String, app: String, note: String? = nil) {
        DispatchQueue.main.async {
            AuditLog.shared.record(action, account: account, app: app, note: note)
        }
    }
}
