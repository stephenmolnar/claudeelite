import Foundation
import Network

@MainActor
@Observable
final class BonjourBrowser {
    static let serviceType = "_claudeelite._tcp"

    private(set) var devices: [DiscoveredDevice] = []
    private var browser: NWBrowser?
    private var resolvers: [String: NWConnection] = [:]

    var onResolve: ((DiscoveredDevice) -> Void)?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handle(results: results)
            }
        }
        b.stateUpdateHandler = { state in
            if case .failed = state {
                Task { @MainActor in self.restart() }
            }
        }
        browser = b
        b.start(queue: .global(qos: .userInitiated))
    }

    func stop() {
        browser?.cancel()
        browser = nil
        for c in resolvers.values { c.cancel() }
        resolvers.removeAll()
    }

    /// Drop every cached host/port and re-browse from scratch. `handle` never
    /// re-resolves a device it already resolved, so once the Mac's DHCP lease
    /// hands it a new LAN IP the browser keeps replaying the old one forever
    /// and the app sits on a dead base URL. The health poll calls this when the
    /// Mac stops answering, which is exactly when the cached address is suspect.
    func forceRefresh() {
        NSLog("CEL_DIAG bonjour forceRefresh (dropping %d cached)", devices.count)
        for i in devices.indices {
            devices[i].host = nil
            devices[i].port = nil
        }
        restart()
    }

    private func restart() {
        stop()
        start()
    }

    private func handle(results: Set<NWBrowser.Result>) {
        NSLog("CEL_DIAG bonjour browse results=%d", results.count)
        var next: [DiscoveredDevice] = []
        for r in results {
            guard case let .service(name, type, domain, _) = r.endpoint else { continue }
            let dev = devices.first(where: { $0.id == name }) ?? DiscoveredDevice(id: name, name: name, host: nil, port: nil)
            next.append(dev)
            if !dev.resolved {
                // Rebuild the endpoint with `interface: nil`. Browse results are
                // per-interface, and with `includePeerToPeer` on we get one
                // pinned to AWDL — connecting over that hangs forever (the Mac
                // only listens on Wi-Fi), which is why resolution silently never
                // completed and a changed LAN IP never self-healed.
                let clean = NWEndpoint.service(name: name, type: type, domain: domain, interface: nil)
                resolve(endpoint: clean, name: name) { [weak self] host, port in
                    guard let self else { return }
                    NSLog("CEL_DIAG bonjour resolved %@ -> %@:%d", name, host, port)
                    if let idx = self.devices.firstIndex(where: { $0.id == name }) {
                        self.devices[idx].host = host
                        self.devices[idx].port = port
                        self.onResolve?(self.devices[idx])
                    }
                }
            }
        }
        // Keep previously resolved info
        for i in next.indices {
            if let old = devices.first(where: { $0.id == next[i].id }), old.resolved {
                next[i].host = old.host
                next[i].port = old.port
            }
        }
        devices = next
    }

    private func resolve(endpoint: NWEndpoint, name: String, completion: @escaping (String, Int) -> Void) {
        // Wi-Fi/Ethernet only: an AWDL path to the Mac's API port doesn't exist,
        // and letting the connection sit on one is what stalled resolution.
        let params = NWParameters.tcp
        params.prohibitedInterfaceTypes = [.cellular]
        params.includePeerToPeer = false
        // Force IPv4. Left to its own devices the connection happily settles on
        // the Mac's link-local IPv6, which the host filter below then discards —
        // so resolution reached `.ready` and produced nothing, over and over.
        // Pinning v4 makes `remoteEndpoint` the LAN address we actually want.
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)
        resolvers[name] = conn
        // A Bonjour resolve on a healthy LAN takes well under a second. If it
        // hasn't produced a path by now it's wedged (the old failure mode had it
        // pending indefinitely with no state callback) — tear it down so the
        // next browse/forceRefresh gets a clean attempt instead of no-oping on
        // a zombie resolver.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.resolvers[name] === conn else { return }
            NSLog("CEL_DIAG bonjour resolve timed out for %@ — retrying", name)
            conn.cancel()
            self.resolvers[name] = nil
        }
        conn.stateUpdateHandler = { state in
            NSLog("CEL_DIAG bonjour resolve state %@ -> %@", name, "\(state)")
            switch state {
            case .ready:
                if let path = conn.currentPath, let remote = path.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    var hostStr: String
                    switch host {
                    case .ipv4(let a):
                        let s = "\(a)".components(separatedBy: "%").first ?? "\(a)"
                        // Skip IPv4 link-local (169.254/16, APIPA). A multi-homed
                        // Mac advertises mDNS on every interface including
                        // Thunderbolt-bridge / iPhone-USB side-channels that have
                        // only link-local addresses — picking one of those makes
                        // the pair/health request time out because 169.254 isn't
                        // routable from the phone's Wi-Fi.
                        hostStr = s.hasPrefix("169.254.") ? "" : s
                    case .ipv6(let a):
                        let s = "\(a)".components(separatedBy: "%").first ?? "\(a)"
                        // Skip link-local (fe80) / unique-local (fc/fd) IPv6: they
                        // need an interface scope to route and the LAN Mac always
                        // has a usable IPv4. Falling back to these produced an
                        // unreachable base URL and a stuck "Disconnected".
                        hostStr = (s.hasPrefix("fe80") || s.hasPrefix("fc") || s.hasPrefix("fd")) ? "" : s
                    case .name(let n, _): hostStr = n
                    @unknown default: hostStr = ""
                    }
                    if !hostStr.isEmpty {
                        Task { @MainActor in completion(hostStr, Int(port.rawValue)) }
                    } else {
                        NSLog("CEL_DIAG bonjour %@ ready but host unusable: %@", name, "\(host)")
                    }
                } else {
                    NSLog("CEL_DIAG bonjour %@ ready but no remote path", name)
                }
                conn.cancel()
            case .failed, .cancelled:
                Task { @MainActor in self.resolvers[name] = nil }
            default:
                break
            }
        }
        conn.start(queue: .global(qos: .userInitiated))
    }
}

/// Loopback TCP relay to the Mac's Bonjour service with peer-to-peer (AWDL)
/// allowed. URLSession can only dial IPs, and when the router isolates Wi-Fi
/// clients the Mac's LAN IP is unreachable — but the direct AWDL link still
/// works. MacLink offers http://127.0.0.1:<port> as a base URL; every
/// connection to it is piped to the Mac over whichever path Network.framework
/// can actually establish.
final class PeerBridge: @unchecked Sendable {
    static let shared = PeerBridge()
    static let port: UInt16 = 47831

    private let queue = DispatchQueue(label: "cel.peerbridge")
    private let lock = NSLock()
    private var listener: NWListener?
    private var ready = false
    private var serviceName: String?

    var baseURL: URL? {
        lock.lock(); defer { lock.unlock() }
        guard ready, serviceName != nil else { return nil }
        return URL(string: "http://127.0.0.1:\(Self.port)")
    }

    /// (Re)start the loopback listener for the Mac advertised as `name`.
    /// Safe to call repeatedly; iOS invalidates listeners while suspended.
    func start(serviceName name: String) {
        lock.lock()
        serviceName = name
        let running = listener != nil
        lock.unlock()
        guard !running else { return }

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!) else {
            NSLog("CEL_DIAG peerbridge listener create failed")
            return
        }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.lock(); self.ready = true; self.lock.unlock()
                NSLog("CEL_DIAG peerbridge ready on 127.0.0.1:%d", Int(Self.port))
            case .failed(let err):
                NSLog("CEL_DIAG peerbridge failed %@", "\(err)")
                l?.cancel()
                self.reset()
            case .cancelled:
                self.reset()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] inbound in self?.relay(inbound) }
        lock.lock(); listener = l; lock.unlock()
        l.start(queue: queue)
    }

    private func reset() {
        lock.lock(); listener = nil; ready = false; lock.unlock()
    }

    private func relay(_ inbound: NWConnection) {
        lock.lock(); let name = serviceName; lock.unlock()
        guard let name else { inbound.cancel(); return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let outbound = NWConnection(to: .service(name: name, type: BonjourBrowser.serviceType,
                                                 domain: "local.", interface: nil),
                                    using: params)
        let close = { [weak inbound, weak outbound] in
            inbound?.stateUpdateHandler = nil
            outbound?.stateUpdateHandler = nil
            inbound?.cancel()
            outbound?.cancel()
        }
        let halves = HalfCloseCounter(onBothDone: close)
        outbound.stateUpdateHandler = { [weak outbound] state in
            guard let outbound else { return }
            switch state {
            case .ready:
                if let path = outbound.currentPath {
                    NSLog("CEL_DIAG peerbridge connected via %@",
                          path.availableInterfaces.map(\.name).joined(separator: ","))
                }
            case .failed, .cancelled: close()
            default: break
            }
        }
        inbound.stateUpdateHandler = { state in
            if case .failed = state { close() }
            if case .cancelled = state { close() }
        }
        inbound.start(queue: queue)
        outbound.start(queue: queue)
        pipe(from: inbound, to: outbound, halves: halves, close: close)
        pipe(from: outbound, to: inbound, halves: halves, close: close)
    }

    private func pipe(from src: NWConnection, to dst: NWConnection,
                      halves: HalfCloseCounter, close: @escaping () -> Void) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { err in
                    if err != nil { close() }
                })
            }
            if isComplete || error != nil {
                dst.send(content: nil, contentContext: .finalMessage, isComplete: true,
                         completion: .contentProcessed { _ in })
                if error != nil { close() } else { halves.finish() }
                return
            }
            self?.pipe(from: src, to: dst, halves: halves, close: close)
        }
    }
}

/// Closes a relayed pair once both directions have hit EOF.
private final class HalfCloseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var done = 0
    private let onBothDone: () -> Void
    init(onBothDone: @escaping () -> Void) { self.onBothDone = onBothDone }
    func finish() {
        lock.lock(); done += 1; let both = done == 2; lock.unlock()
        if both { onBothDone() }
    }
}
