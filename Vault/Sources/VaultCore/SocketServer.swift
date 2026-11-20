import Foundation
import Darwin
import Combine
import Socket

/// Vault-flavoured wrapper around Socket.SocketServer. Owns the inventory,
/// renders vault op-handlers atop the generic transport, and exposes the
/// @Published surface the GUI's APIView binds to.
@MainActor
public final class SocketServer: ObservableObject {
    public static let shared = SocketServer()

    @Published public private(set) var isRunning = false
    @Published public private(set) var lastError: String? = nil
    @Published public private(set) var requestCount: Int = 0
    @Published public private(set) var rejectionCount: Int = 0
    @Published public private(set) var inventoryAppCount: Int = 0
    @Published public private(set) var socketPath: String = VaultWire.socketPath
    @Published public private(set) var sessionCount: Int = 0
    @Published public private(set) var managedByDaemon: Bool = false
    @Published public private(set) var inventoryHashHex: String = ""

    nonisolated(unsafe) private var inventory: Inventory?
    private let inventoryLock = NSLock()
    private var server: Socket.SocketServer?
    private var cancellables: Set<AnyCancellable> = []

    public init() {}

    public func start(daemonMode: Bool = false) {
        let inv: Inventory
        let hashHex: String
        do {
            let loaded = try Inventory.loadWithIntegrity()
            inv = loaded.0
            hashHex = loaded.1
            inventoryLock.lock()
            self.inventory = inv
            inventoryLock.unlock()
            self.inventoryAppCount = inv.apps.count
            self.inventoryHashHex = hashHex
            NSLog("Vault: inventory loaded — sha256:\(hashHex) apps=\(inv.apps.count) secrets=\(inv.secrets.count)")
        } catch {
            self.lastError = "inventory.json failed to load: \(error)"
            NSLog("Vault: inventory.json failed to load: \(error)")
            return
        }

        let allowedProvider: @Sendable () -> Set<String> = { [weak self] in
            guard let self else { return [] }
            self.inventoryLock.lock(); defer { self.inventoryLock.unlock() }
            return Set(self.inventory?.apps.keys ?? [:].keys)
        }

        let config = SocketServerConfig(
            socketPath: VaultWire.socketPath,
            teamID: inv.team_id,
            rateLimitPerMinute: 600,
            sessionTTL: 3600,
            allowedBundleIDsProvider: allowedProvider,
            requirementOverridesProvider: { [weak self] in
                guard let self else { return [:] }
                self.inventoryLock.lock(); defer { self.inventoryLock.unlock() }
                return self.inventory?.requirementOverrides ?? [:]
            }
        )

        let socketServer = Socket.SocketServer(config: config)
        self.server = socketServer

        socketServer.$isRunning.sink { [weak self] in self?.isRunning = $0 }.store(in: &cancellables)
        socketServer.$lastError.sink { [weak self] in self?.lastError = $0 }.store(in: &cancellables)
        socketServer.$requestCount.sink { [weak self] in self?.requestCount = $0 }.store(in: &cancellables)
        socketServer.$rejectionCount.sink { [weak self] in self?.rejectionCount = $0 }.store(in: &cancellables)
        socketServer.$sessionCount.sink { [weak self] in self?.sessionCount = $0 }.store(in: &cancellables)
        socketServer.$managedByDaemon.sink { [weak self] in self?.managedByDaemon = $0 }.store(in: &cancellables)

        socketServer.start(daemonMode: daemonMode) { [weak self] req, peer, sessions in
            VaultOps.handle(request: req, peer: peer, sessions: sessions, inventoryProvider: { [weak self] in
                guard let self else { return nil }
                self.inventoryLock.lock(); defer { self.inventoryLock.unlock() }
                return self.inventory
            })
        }

        if socketServer.isRunning {
            AuditLog.shared.record(
                "server-started", account: "",
                note: "unix-socket \(VaultWire.socketPath) daemon=\(daemonMode) inventory-sha256=\(inventoryHashHex)"
            )
        } else if socketServer.managedByDaemon {
            NSLog("Vault: socket already bound by daemon — GUI runs in management-only mode")
        }
    }

    public func stop() {
        server?.stop()
    }
}
