import Foundation
import Darwin
import VaultCore

// Headless secret-server daemon. Managed by launchd via
// ~/Library/LaunchAgents/com.stephen.vaultd.plist (KeepAlive=true,
// RunAtLoad=true). No GUI, no Cocoa — just SocketServer + AuditLog +
// the Inventory-driven scope enforcement that lives in VaultCore.
//
// Crash semantics: if anything inside SocketServer.start() preconditionFailures,
// launchd respawns us within ThrottleInterval (5s). The audit log captures
// the "server-started" event each cycle so the GUI's audit tab shows the
// recovery as a discrete pair of restart entries.
//
// Modes:
//   vaultd                   — normal daemon, runs forever
//   vaultd --self-test       — exercise inventory load, hash, peer
//                                 verifier (local), audit-log,
//                                 fake-socket defense, then exit
//                                 with status code

let args = CommandLine.arguments

// Ignore SIGPIPE so a client that disconnects mid-write doesn't terminate
// the daemon. Default Unix behavior is SIGPIPE → exit on write to a
// closed peer; for a long-running socket server, every disconnecting
// client would otherwise kill us. The acceptLoop handles EPIPE explicitly.
signal(SIGPIPE, SIG_IGN)

if args.contains("--self-test") {
    SelfTest.run()
    exit(SelfTest.failureCount == 0 ? 0 : 1)
}

NSLog("vaultd: starting (pid \(getpid()))")

// Diagnostic: which keychain accounts can this binary actually see?
// Logs once at startup so we can correlate "read-miss" audit entries
// against the daemon's actual visibility into the keychain partition.
let visibleAccounts = KeychainStore.allAccounts()
NSLog("vaultd: keychain visibility — %d accounts: %@",
      visibleAccounts.count, visibleAccounts.joined(separator: ","))

DispatchQueue.main.async {
    SocketServer.shared.start(daemonMode: true)
}

RunLoop.main.run()
