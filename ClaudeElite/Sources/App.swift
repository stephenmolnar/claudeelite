import SwiftUI
import AppKit

struct ClaudeEliteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                // Fill whatever window size we're given — no intrinsic min.
                // A `.frame(min*)` here told SwiftUI the content wants at
                // least that size, and when the window was smaller the
                // content rendered at the larger size and got centered,
                // clipping all four corners of the UI.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .textSelection(.enabled)
                .task { await Secrets.bootstrap() }
        }
        .defaultSize(width: 1500, height: 940)

        MenuBarExtra {
            MenuBarPanel()
        } label: {
            HStack(spacing: 3) {
                Text("◆").font(.system(size: 12, weight: .bold))
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Let floating terminal panels keep the app alive
        return ClaudeWindowManager.shared.openCount == 0
    }

    /// Held for the app's lifetime so macOS doesn't put ClaudeElite into App Nap
    /// while the Mac is locked. Without it the API server's windows aren't
    /// visible, the kernel suspends its timers / scheduling, and inbound TCP
    /// SYNs from the iPhone companion queue up in the socket backlog unanswered
    /// — so "chat works when unlocked, dies when locked."
    private var sleepAssertion: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        self.sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "ClaudeElite API server must stay reachable from the iPhone companion while the Mac is locked"
        )
        // Demo Mode: every store above/below already resolves to the demo
        // container when it's active. Seed it once, before the panels read.
        DemoSeeder.seedIfNeeded()
        _ = SessionStore.shared
        _ = SkillCatalog.shared
        _ = CopyAuditStore.shared
        // Touch the dictation store so its voice_dictations table exists from
        // launch (visible in the Database viewer before the first dictation).
        _ = DictationStore.shared
        // Start the daily dictation-review scheduler (reads the day's dictations,
        // flags likely misrecognitions, surfaces action items in the Voice tab).
        _ = DictationReviewStore.shared
        RemoteReplicaDrainer.shared.start()
        // Mirror the continuous conversation backups to the second Expansion
        // drive, fire a rate-limited "backups healthy" push, and expose backup
        // health to the Scrub tab.
        BackupWatcher.shared.start()
        LEDModeEngine.shared.start()
        // Real-time changelog + model-release sync: polls the Claude Code
        // changelog, the Claude Platform release notes, and the live model
        // list; badges the Updates tab and fires a notification the moment a
        // new model ships so you never miss a launch again.
        ChangelogStore.shared.start()
        TicketAPIServer.shared.start()
        // Open + renew a NAT-PMP port-mapping on the home router so the iPhone
        // companion can reach this Mac over cellular — no VPN/tunnel/VPS.
        RemoteAccessManager.shared.start()
        MCPHubServer.shared.start()
        // Context Sources: keep the local email index + corpus fresh across all
        // Vault mailboxes so any session's agent can search recent mail on demand.
        EmailSync.shared.start()
        TicketReactions.install()
        // One-time nag to grant Full Disk Access. Without FDA, macOS prompts
        // every time the app touches Documents / Desktop / Downloads / Photos
        // / Apple Music / removable volumes — and the prompt loop is the #1
        // user complaint. Skipped silently once FDA is granted.
        PermissionsHelper.promptIfNeeded()
        // Spawn the TCC notification screenshot helper. Auto-screenshots every
        // system permission dialog the OS shows so we have evidence trails when
        // debugging permission flows. Screen Recording + Accessibility only —
        // no microphone. Idempotent — bails if already running.
        TCCNotificationScreenshotLauncher.startIfBundled()
        // Import real historical usage from ~/.claude/projects/**/*.jsonl on
        // first launch so every dashboard has real numbers immediately.
        HistoricalImporter.autoImportIfNeeded()
        // Re-attach to any claude subprocess that's still streaming from a
        // previous ClaudeElite launch (e.g. killed mid-build).
        Task { @MainActor in
            // Prove every "running" background task against the live OS process
            // instead of trusting stale state from before the last quit/crash,
            // then hand the ledger to the warden: it adopts each task's real
            // process, watches it with kqueue, and escalates anything that
            // blows its deadline back into the thread that started it.
            BackgroundTaskStore.shared.reconcileOnLaunch()
            BackgroundTaskWarden.shared.start()
            for row in SessionStore.shared.sessions where SessionBridge.isRunning(for: row.id) {
                let s = ClaudeSession(id: row.id, title: row.title, workingDir: row.workingDir)
                if let cfg = SessionStore.shared.loadConfig(for: row.id) { s.config = cfg }
                s.events = SessionStore.shared.loadEvents(for: row.id)
                s.recomputeRunFlags()
                s.totalCostUsd = row.totalCost
                s.primeStreamUuidsFromEvents()
                SessionStore.shared.liveSessions[row.id] = s
                s.reattachIfRunning()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        NSApp.windows.first(where: { !($0 is NSPanel) })?.makeKeyAndOrderFront(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Durability: if the user quits mid-dictation, the in-flight buffer would
        // otherwise be discarded with the process. Flush every live cycle to disk
        // so no dictated words are lost across an app quit.
        MainActor.assumeIsolated {
            DictationStore.shared.flushAllLive(reason: "terminate")
        }
    }
}

struct MenuBarPanel: View {
    @Bindable var led = LEDModeEngine.shared
    @Bindable var store = SessionStore.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ClaudeLogo(tint: led.modulatedAccent(), size: 14)
                Text("Claude Elite")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                Spacer()
                Circle().fill(led.modulatedAccent())
                    .frame(width: 8, height: 8)
            }
            Divider()
            HStack {
                Text("Sessions").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Text("\(store.sessions.count)")
                    .font(.system(size: 10, design: .monospaced))
            }
            HStack {
                Text("Floating").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Text("\(ClaudeWindowManager.shared.openCount)")
                    .font(.system(size: 10, design: .monospaced))
            }
            HStack {
                Text("LED").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Text(led.mode.rawValue)
                    .font(.system(size: 10, design: .monospaced))
            }
            Divider()
            Button(action: {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { !($0 is NSPanel) })?.makeKeyAndOrderFront(nil)
            }) {
                HStack {
                    Image(systemName: "macwindow")
                    Text("Open Dashboard")
                    Spacer()
                }.font(.system(size: 11))
            }.buttonStyle(.plain)
            Button(action: {
                ClaudeWindowManager.shared.closeAll()
            }) {
                HStack {
                    Image(systemName: "xmark.rectangle")
                    Text("Close all widgets")
                    Spacer()
                }.font(.system(size: 11))
            }.buttonStyle(.plain)
            Divider()
            Button(action: { NSApp.terminate(nil) }) {
                HStack { Image(systemName: "power"); Text("Quit"); Spacer() }
                    .font(.system(size: 11))
            }.buttonStyle(.plain)
        }
        .padding(12)
        .frame(width: 240)
    }
}
