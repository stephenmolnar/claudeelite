import Foundation

public enum Wire {
    public struct Request: Codable, Sendable {
        public let op: String
        public let request_id: String
        public let session: String?
        public let payload: Data?

        public init(op: String, request_id: String, session: String? = nil, payload: Data? = nil) {
            self.op = op
            self.request_id = request_id
            self.session = session
            self.payload = payload
        }
    }

    public struct Response: Codable, Sendable {
        public let ok: Bool
        public let request_id: String
        public let session: String?
        public let payload: Data?
        public let error_code: String?
        public let error: String?

        public init(
            ok: Bool, request_id: String,
            session: String? = nil,
            payload: Data? = nil,
            error_code: String? = nil, error: String? = nil
        ) {
            self.ok = ok; self.request_id = request_id
            self.session = session
            self.payload = payload
            self.error_code = error_code; self.error = error
        }
    }

    public enum ErrorCode {
        public static let sessionInvalid     = "session-invalid"
        public static let outOfScope         = "out-of-scope"
        public static let keyNotFound        = "key-not-found"
        public static let unauthorized       = "unauthorized"
        public static let bundleNotAllowed   = "bundle-not-allowed"
        public static let signatureInvalid   = "signature-invalid"
        public static let malformedRequest   = "malformed-request"
        public static let rateLimited        = "rate-limited"
        public static let internalError      = "internal-error"
    }
}

public extension Wire.Response {
    static func errored(_ message: String, code: String, requestID: String) -> Wire.Response {
        Wire.Response(ok: false, request_id: requestID, error_code: code, error: message)
    }
    static func ok(requestID: String, session: String? = nil, payload: Data? = nil) -> Wire.Response {
        Wire.Response(ok: true, request_id: requestID, session: session, payload: payload)
    }
}
