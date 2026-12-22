import SwiftUI
import AppKit
import VaultCore

@main
struct VaultApp: App {
    @StateObject private var store = VaultStore()
    @StateObject private var health = VaultHealth.shared
    @NSApplicationDelegateAdaptor(VaultAppDelegate.self) var appDelegate

    init() {
        Demo.prepare()
        // Headless seed mode. Run as:
        //   /Applications/Vault.app/Contents/MacOS/Vault --seed-keychain < items.json
        // where items.json is `[{"account":"X","value":"Y"}, ...]`. Writes
        // each item directly into the data-protection keychain access group
        // (Vault is signed for it) and exits without showing the GUI.
        // No prompts: Vault is the writer, so no foreign-app ACL check.
        if CommandLine.arguments.contains("--seed-keychain") {
            let raw = FileHandle.standardInput.readDataToEndOfFile()
            struct Item: Decodable { let account: String; let value: String }
            guard let items = try? JSONDecoder().decode([Item].self, from: raw) else {
                FileHandle.standardError.write(Data("seed-keychain: stdin must be a JSON array of {account,value}\n".utf8))
                exit(2)
            }
            var ok = 0, failed = 0
            for it in items {
                if KeychainStore.write(account: it.account, value: it.value) { ok += 1 } else { failed += 1 }
            }
            FileHandle.standardOutput.write(Data("seeded \(ok) item\(ok == 1 ? "" : "s"), \(failed) failed\n".utf8))
            exit(failed == 0 ? 0 : 1)
        }
    }

    var body: some Scene {
        WindowGroup("Vault") {
            ContentView()
                .environmentObject(store)
                .environmentObject(health)
                .onAppear {
                    // No SocketServer.start() — the GUI is never the
                    // server. The daemon (vaultd) is the only process
                    // that owns the socket. Health badge probes its
                    // liveness; it does NOT bind the socket itself.
                    health.start()
                    PendingStore.shared.start()
                    // Background sweep — runs the issuer-side health
                    // probe for every set secret on a per-kind cadence
                    // (6h for X cookies, 24h for bearers / API keys).
                    if !Demo.on { HealthSweep.shared.start(store: store) }
                }
        }
        .windowResizability(.contentSize)
    }
}

final class VaultAppDelegate: NSObject, NSApplicationDelegate {
    private var observer: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Block screen capture / recording / AirPlay mirroring of every
        // Vault window. macOS renders captured frames as black for
        // windows whose `sharingType == .none`.
        if Demo.on { return }
        for w in NSApp.windows { w.sharingType = .none }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil, queue: .main
        ) { note in
            (note.object as? NSWindow)?.sharingType = .none
        }
    }
}
