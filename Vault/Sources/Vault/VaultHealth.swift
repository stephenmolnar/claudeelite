import Foundation
import Socket
import VaultCore

/// Live, contract-level health probe for the vault daemon. Replaces the
/// old "did THIS process bind the socket" status with a real "can a real
/// client read a real secret over the socket right now" check, because
/// the latter is what every consumer app actually depends on.
///
/// Probes every `interval` seconds:
///   1. Open a unix-domain connection to the daemon's socket.
///   2. Peer-verify the server (com.stephen.vault, team W2R9K924TP).
///   3. Send `{op: "ping"}` (or `enroll` if ping is unsupported).
///   4. Decode the response.
///
/// Result mapping:
///   • All four steps succeed → `.online`
///   • Connect fails (no socket / refused) → `.offline`
///   • Connect succeeds but peer-verify or decode fails → `.degraded`
///   • Probe hasn't run yet → `.unknown`
@MainActor
public final class VaultHealth: ObservableObject {
    public static let shared = VaultHealth()

    public enum State: Sendable, Equatable {
        case unknown
        case online
        case degraded(reason: String)
        case offline(reason: String)
    }

    @Published public private(set) var state: State = .unknown
    @Published public private(set) var lastChecked: Date? = nil
    @Published public private(set) var roundTripMs: Int = 0

    private var timer: Timer?
    private let interval: TimeInterval = 3
    private let clientConfig: SocketClientConfig

    public init() {
        self.clientConfig = SocketClientConfig(
            socketPath: VaultWire.socketPath,
            expectedServerBundleID: VaultWire.expectedServerBundleID,
            teamID: "W2R9K924TP"
        )
    }

    public func start() {
        if Demo.on { state = .online; roundTripMs = 4; return }
        guard timer == nil else { return }
        // Probe immediately on start, then every `interval` seconds.
        Task { await self.probe() }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.probe() }
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func probe() async {
        let started = Date()
        // Run on a detached task so the network I/O doesn't block the
        // main thread; result is published back on MainActor.
        let result: State = await Task.detached(priority: .utility) { [config = self.clientConfig] in
            // Pre-flight: socket file must exist. Saves a slow connect-refused.
            if !FileManager.default.fileExists(atPath: config.socketPath) {
                return State.offline(reason: "socket file missing at \(config.socketPath)")
            }
            do {
                // Send `health` — the daemon reports its keychain visibility.
                // A round-trip that succeeds but returns 0 means the daemon
                // is up but partitioned away from the keychain (e.g.
                // missing keychain-access-groups entitlement); we previously
                // shipped that broken state for hours because the old probe
                // only checked socket round-trip via enroll. Treat 0 as
                // degraded so the badge reflects "can serve secrets."
                let req = Socket.Wire.Request(op: VaultWire.Op.health, request_id: UUID().uuidString)
                let resp = try Socket.SocketClient.send(req, config: config)
                guard resp.ok, let payload = resp.payload else {
                    return State.degraded(reason: "health: \(resp.error_code ?? "no payload")")
                }
                let body: VaultWire.HealthResponse
                do { body = try JSONDecoder().decode(VaultWire.HealthResponse.self, from: payload) }
                catch { return State.degraded(reason: "health decode: \(error)") }
                if body.keychain_visible <= 0 {
                    return State.degraded(reason: "daemon up, keychain empty (entitlement?)")
                }
                return State.online
            } catch SocketClientError.connectFailed(let e) {
                return State.offline(reason: "connect errno=\(e)")
            } catch SocketClientError.peerVerificationFailed(let s) {
                return State.degraded(reason: "peer verify: \(s)")
            } catch SocketClientError.decodeFailed(let s) {
                return State.degraded(reason: "decode: \(s)")
            } catch {
                return State.degraded(reason: "\(error)")
            }
        }.value

        self.state = result
        self.lastChecked = Date()
        self.roundTripMs = Int(Date().timeIntervalSince(started) * 1000)
    }
}
