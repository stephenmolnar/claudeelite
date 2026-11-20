import Foundation
import Darwin
import SystemConfiguration

/// Gives the ClaudeEliteMobile iPhone companion a route to this Mac from OUTSIDE
/// the home LAN (e.g. on cellular) with NO third-party tunnel, VPN, relay, or
/// rented server. It speaks NAT-PMP (RFC 6886 — Apple's own protocol) directly
/// to the home router to:
///   1. learn this network's public IPv4 (no external "what's my IP" service), and
///   2. create + renew a TCP port-mapping so the router forwards
///      <public-ip>:<external-port> to this Mac's API listener.
/// Whenever the public endpoint changes it pushes the new {host,port} to paired
/// phones over APNs (see PushNotifier.notifyHostChanged) so the phone self-heals
/// after the ISP rotates the address while you're away.
@MainActor
final class RemoteAccessManager {
    static let shared = RemoteAccessManager()

    private(set) var publicIP: String?
    private(set) var mappedPort: UInt16 = 0
    private(set) var lastError: String?
    private(set) var lastRefresh: Date?

    private var timer: Timer?
    /// Lifetime (seconds) we ask the router to hold the mapping. We renew at
    /// well under this so the hole never lapses between ticks.
    private let mappingLifetime: UInt32 = 7200
    private var pushedEndpoint: String?     // "ip:port" last announced to phones

    /// Whether to open a WAN port-mapping at all. Defaults ON (the companion is
    /// the whole point), but leaves a kill-switch: set `remote.wan.enabled`=false
    /// to keep the server LAN-only.
    static var enabled: Bool {
        (UserDefaults.standard.object(forKey: "remote.wan.enabled") as? Bool) ?? true
    }

    private init() {}

    func start() {
        guard Self.enabled else { return }
        refresh()
        // Renew comfortably inside the 7200s lease; also re-detects a changed
        // public IP and re-maps if the router rebooted and forgot the mapping.
        timer = Timer.scheduledTimer(withTimeInterval: 3000, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// The current public endpoint, if a mapping is live.
    var remoteEndpoint: (host: String, port: Int)? {
        guard let ip = publicIP, mappedPort != 0 else { return nil }
        return (ip, Int(mappedPort))
    }

    /// One NAT-PMP cycle: external-IP request + TCP map for the API port.
    func refresh() {
        guard Self.enabled else { return }
        guard let gw = Self.defaultGatewayIPv4() else {
            lastError = "no default gateway"; return
        }
        let internalPort = TicketAPIServer.shared.port
        guard internalPort != 0 else { return }
        let lifetime = mappingLifetime
        Task.detached { [weak self] in
            let ip = Self.natpmpExternalIP(gateway: gw)
            let mapped = Self.natpmpMapTCP(gateway: gw, internalPort: internalPort, lifetime: lifetime)
            await MainActor.run {
                guard let self else { return }
                self.lastRefresh = Date()
                if let ip { self.publicIP = ip }
                if let mapped, mapped != 0 { self.mappedPort = mapped }
                if ip == nil && mapped == nil {
                    self.lastError = "router did not answer NAT-PMP"
                } else {
                    self.lastError = nil
                }
                self.announceIfChanged()
            }
        }
    }

    private func announceIfChanged() {
        guard let ip = publicIP, mappedPort != 0 else { return }
        let endpoint = "\(ip):\(mappedPort)"
        guard endpoint != pushedEndpoint else { return }
        pushedEndpoint = endpoint
        NSLog("[RemoteAccess] public endpoint \(endpoint) — announcing to phones")
        PushNotifier.shared.notifyHostChanged(host: ip, port: Int(mappedPort))
    }

    // MARK: - NAT-PMP wire protocol (UDP :5351 to the default gateway)

    /// The home router's IPv4, via SystemConfiguration (no shelling out, no guess).
    static func defaultGatewayIPv4() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ClaudeElite.RemoteAccess" as CFString, nil, nil),
              let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let router = global["Router"] as? String, !router.isEmpty else { return nil }
        return router
    }

    /// External-address request (opcode 0). Returns dotted IPv4 or nil.
    nonisolated static func natpmpExternalIP(gateway: String) -> String? {
        guard let r = natpmpRequest(gateway: gateway, payload: [0, 0], minLen: 12),
              r[1] == 128, r[2] == 0, r[3] == 0 else { return nil }
        return "\(r[8]).\(r[9]).\(r[10]).\(r[11])"
    }

    /// TCP map request (opcode 2). Returns the external port the router assigned.
    nonisolated static func natpmpMapTCP(gateway: String, internalPort: UInt16, lifetime: UInt32) -> UInt16? {
        var p: [UInt8] = [0, 2, 0, 0]
        p += [UInt8(internalPort >> 8), UInt8(internalPort & 0xff)]   // internal port
        p += [UInt8(internalPort >> 8), UInt8(internalPort & 0xff)]   // suggested external = same
        p += [UInt8((lifetime >> 24) & 0xff), UInt8((lifetime >> 16) & 0xff),
              UInt8((lifetime >> 8) & 0xff), UInt8(lifetime & 0xff)]
        guard let r = natpmpRequest(gateway: gateway, payload: p, minLen: 16),
              r[1] == 130, r[2] == 0, r[3] == 0 else { return nil }
        return (UInt16(r[10]) << 8) | UInt16(r[11])
    }

    /// Send a NAT-PMP request to gateway:5351 and read one reply (2s timeout).
    nonisolated private static func natpmpRequest(gateway: String, payload: [UInt8], minLen: Int) -> [UInt8]? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(5351).bigEndian
        guard inet_pton(AF_INET, gateway, &addr.sin_addr) == 1 else { return nil }

        let sent = withUnsafePointer(to: &addr) { aptr in
            aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                payload.withUnsafeBytes { raw in
                    sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent >= 0 else { return nil }

        var resp = [UInt8](repeating: 0, count: 16)
        let n = recv(fd, &resp, resp.count, 0)
        guard n >= minLen else { return nil }
        return Array(resp.prefix(Int(n)))
    }
}
