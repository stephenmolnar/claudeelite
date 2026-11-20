import Foundation
import Network
import CryptoKit

/// Minimal RFC 6455 WebSocket server for `TicketAPIServer` — runs over an
/// already-upgraded NWConnection. Handles handshake validation, frame
/// parsing (FIN, opcode, mask, ext payload length 16/64), ping/pong,
/// close, and text-frame send. Localhost-only; we control both ends so
/// we don't bother with permessage-deflate or extensions.
final class WebSocketSession {

    // RFC 6455 magic GUID.
    static let magicGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    let id: UUID
    let conn: NWConnection
    let onText: (String) -> Void
    let onClose: () -> Void
    private var rxBuffer = Data()
    private var closing = false
    let queue: DispatchQueue

    init(id: UUID = UUID(),
         conn: NWConnection,
         queue: DispatchQueue,
         onText: @escaping (String) -> Void,
         onClose: @escaping () -> Void) {
        self.id = id
        self.conn = conn
        self.queue = queue
        self.onText = onText
        self.onClose = onClose
    }

    /// Build a 101 Switching Protocols response from a handshake key.
    static func handshakeResponse(key: String, protocolHeader: String?) -> Data {
        let accept = Self.acceptValue(for: key)
        var head = "HTTP/1.1 101 Switching Protocols\r\n"
        head += "Upgrade: websocket\r\n"
        head += "Connection: Upgrade\r\n"
        head += "Sec-WebSocket-Accept: \(accept)\r\n"
        if let p = protocolHeader, !p.isEmpty {
            head += "Sec-WebSocket-Protocol: \(p)\r\n"
        }
        head += "\r\n"
        return Data(head.utf8)
    }

    static func acceptValue(for key: String) -> String {
        let combined = key + magicGUID
        let digest = Insecure.SHA1.hash(data: Data(combined.utf8))
        return Data(digest).base64EncodedString()
    }

    /// Begin reading frames; runs forever until peer closes or we close.
    func start() {
        readMore()
    }

    /// Send a text frame (FIN=1, opcode=1, unmasked).
    func sendText(_ text: String) {
        let payload = Data(text.utf8)
        send(opcode: 0x1, payload: payload)
    }

    /// Send a close frame and tear down the connection.
    func sendClose(code: UInt16 = 1000, reason: String = "") {
        if closing { return }
        closing = true
        var data = Data()
        data.append(UInt8(code >> 8))
        data.append(UInt8(code & 0xFF))
        data.append(Data(reason.utf8))
        send(opcode: 0x8, payload: data) { [weak self] in
            self?.conn.cancel()
            self?.onClose()
        }
    }

    // MARK: - Frame I/O

    private func send(opcode: UInt8, payload: Data, completion: (() -> Void)? = nil) {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F)) // FIN=1
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(126)
            frame.append(UInt8(len >> 8))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            for i in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len >> i) & 0xFF))
            }
        }
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { _ in completion?() })
    }

    private func readMore() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                NSLog("[WS] receive error: \(error)")
                self.cleanup(); return
            }
            if let data { self.rxBuffer.append(data) }
            self.parseFrames()
            if isComplete {
                self.cleanup(); return
            }
            if !self.closing { self.readMore() }
        }
    }

    private func parseFrames() {
        while rxBuffer.count >= 2 {
            let b0 = rxBuffer[rxBuffer.startIndex]
            let b1 = rxBuffer[rxBuffer.startIndex + 1]
            let _ = (b0 & 0x80) != 0  // FIN — we don't fragment in practice
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var headerLen = 2
            var payloadLen = Int(b1 & 0x7F)
            if payloadLen == 126 {
                guard rxBuffer.count >= 4 else { return }
                payloadLen = Int(rxBuffer[rxBuffer.startIndex + 2]) << 8
                    | Int(rxBuffer[rxBuffer.startIndex + 3])
                headerLen += 2
            } else if payloadLen == 127 {
                guard rxBuffer.count >= 10 else { return }
                payloadLen = 0
                for i in 0..<8 {
                    payloadLen = (payloadLen << 8) |
                        Int(rxBuffer[rxBuffer.startIndex + 2 + i])
                }
                headerLen += 8
            }
            var maskKey: [UInt8] = []
            if masked {
                guard rxBuffer.count >= headerLen + 4 else { return }
                for i in 0..<4 {
                    maskKey.append(rxBuffer[rxBuffer.startIndex + headerLen + i])
                }
                headerLen += 4
            }
            guard rxBuffer.count >= headerLen + payloadLen else { return }
            var payload = rxBuffer.subdata(in:
                (rxBuffer.startIndex + headerLen)..<(rxBuffer.startIndex + headerLen + payloadLen)
            )
            if masked && !maskKey.isEmpty {
                for i in 0..<payload.count {
                    payload[payload.startIndex + i] ^= maskKey[i % 4]
                }
            }
            // Consume from buffer.
            rxBuffer.removeFirst(headerLen + payloadLen)
            handleFrame(opcode: opcode, payload: payload)
        }
    }

    private func handleFrame(opcode: UInt8, payload: Data) {
        switch opcode {
        case 0x1: // text
            if let s = String(data: payload, encoding: .utf8) { onText(s) }
        case 0x2: // binary — we only do JSON; treat as text
            if let s = String(data: payload, encoding: .utf8) { onText(s) }
        case 0x8: // close
            sendClose()
        case 0x9: // ping
            send(opcode: 0xA, payload: payload)
        case 0xA: // pong
            break
        default:
            // unsupported (e.g. continuation 0x0); ignore for now
            break
        }
    }

    private func cleanup() {
        if !closing {
            closing = true
            conn.cancel()
            onClose()
        }
    }
}
