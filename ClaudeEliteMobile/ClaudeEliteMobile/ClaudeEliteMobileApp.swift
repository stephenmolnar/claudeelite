import SwiftUI
import UserNotifications
import UIKit

/// Bridges the UIKit push-registration callbacks to MacLink (which owns the
/// server connection and forwards the device token to the Mac).
enum PushInbox {
    static var deviceToken: String?
    static var onToken: ((String) -> Void)?
    static var onRemoteEndpoint: ((String, Int) -> Void)?

    static func deliver(token: String) {
        deviceToken = token
        onToken?(token)
    }

    /// Pull a pushed WAN endpoint (remoteHost/remotePort) out of any push payload
    /// and hand it to MacLink. Every push the Mac sends carries these, so the
    /// phone's stored address self-heals whenever a notification arrives.
    static func applyEndpoint(from userInfo: [AnyHashable: Any]) {
        guard let host = userInfo["remoteHost"] as? String, !host.isEmpty else { return }
        let port: Int
        if let p = userInfo["remotePort"] as? Int { port = p }
        else if let s = userInfo["remotePort"] as? String, let p = Int(s) { port = p }
        else { return }
        onRemoteEndpoint?(host, port)
    }
}

@main
struct ClaudeEliteMobileApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var link = MacLink()
    @State private var shareDraft: ShareDraft?
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(link)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .sheet(item: $shareDraft) { draft in
                    ShareIntakeView(initialText: draft.text)
                        .environment(link)
                        .preferredColorScheme(.dark)
                        .tint(Theme.accent)
                }
                .onOpenURL { _ in checkPendingShare() }
                .onAppear { checkPendingShare() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                link.onForeground(); checkPendingShare()
                // Returning to the app may reveal a model added while away.
                NotificationCenter.default.post(name: .celModelsChanged, object: nil)
            }
        }
    }

    /// Pull a text blob stashed by the Share Extension out of the shared App
    /// Group container and open the intake sheet. Runs on every foreground /
    /// URL open so the handoff is reliable even if the extension's openURL missed.
    private func checkPendingShare() {
        let d = UserDefaults(suiteName: ShareBridge.appGroup)
        guard let text = d?.string(forKey: ShareBridge.pendingTextKey),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        d?.removeObject(forKey: ShareBridge.pendingTextKey)
        d?.removeObject(forKey: ShareBridge.pendingAtKey)
        shareDraft = ShareDraft(text: text)
    }
}

enum ShareBridge {
    static let appGroup = "group.com.stephen.claudeelitemobile"
    static let pendingTextKey = "pendingShareText"
    static let pendingAtKey = "pendingShareAt"
}

struct ShareDraft: Identifiable {
    let id = UUID()
    let text: String
}

/// Presented when text/an email arrives from the Share Extension. Lets the user
/// route it to a brand-new session in a chosen project, or into an existing
/// thread — the shared text lands as the pre-filled composer draft either way.
struct ShareIntakeView: View {
    let initialText: String
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss

    enum Mode: String, CaseIterable, Identifiable {
        case newSession = "New session"
        case existing = "Existing thread"
        var id: String { rawValue }
    }

    @State private var text: String = ""
    @State private var mode: Mode = .newSession
    @State private var projects: [ProjectSummary] = []
    @State private var selectedProjectId: String?
    @State private var threads: [ThreadSummary] = []
    @State private var threadQuery: String = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Shared text") {
                    TextEditor(text: $text).frame(minHeight: 110)
                }
                Section {
                    Picker("Destination", selection: $mode) {
                        ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if mode == .newSession {
                    Section("Project") {
                        if projects.isEmpty {
                            Text("Loading projects…").foregroundStyle(.secondary)
                        }
                        ForEach(projects) { p in
                            Button {
                                selectedProjectId = p.id
                            } label: {
                                HStack {
                                    Text(p.name)
                                    Spacer()
                                    if selectedProjectId == p.id {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Section("Thread") {
                        TextField("Search threads", text: $threadQuery)
                            .onChange(of: threadQuery) { _, _ in Task { await loadThreads() } }
                        ForEach(threads) { t in
                            Button {
                                Task { await sendToExisting(t) }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title ?? "Untitled").lineLimit(1)
                                    if let wd = t.workingDir {
                                        Text(wd).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Share to ClaudeElite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if mode == .newSession {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Start") { Task { await startNew() } }
                            .disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty || selectedProjectId == nil)
                    }
                }
            }
            .task {
                if text.isEmpty { text = initialText }
                await loadProjects()
                await loadThreads()
            }
        }
    }

    private func loadProjects() async {
        do {
            projects = try await link.fetchProjects()
            if selectedProjectId == nil { selectedProjectId = projects.first?.id }
        } catch { self.error = "Couldn't load projects: \(error.localizedDescription)" }
    }

    private func loadThreads() async {
        threads = (try? await link.fetchThreads(limit: 50, query: threadQuery)) ?? []
    }

    private func startNew() async {
        busy = true; defer { busy = false }
        do {
            let resp = try await link.createSession(projectId: selectedProjectId, prompt: nil)
            try? await link.putDraft(sessionId: resp.sessionId, text: text)
            let thread = ThreadSummary(id: resp.sessionId, title: nil, workingDir: resp.workingDir,
                                       updatedAt: nil, totalCost: nil, projectId: selectedProjectId)
            dismiss()
            IntentRouter.shared.openSession(thread: thread)
        } catch { self.error = "Couldn't start session: \(error.localizedDescription)" }
    }

    private func sendToExisting(_ t: ThreadSummary) async {
        busy = true; defer { busy = false }
        do {
            try await link.putDraft(sessionId: t.id, text: text)
            dismiss()
            IntentRouter.shared.openSession(thread: t)
        } catch { self.error = "Couldn't add to thread: \(error.localizedDescription)" }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        }
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        NSLog("CEL_DIAG APNs device token …\(hex.suffix(8))")
        PushInbox.deliver(token: hex)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NSLog("CEL_DIAG APNs register FAILED: \(error.localizedDescription)")
    }

    // Silent (content-available) pushes — including the Mac's "hostUpdate" —
    // arrive here in the background. Apply any WAN endpoint they carry so the
    // phone learns the Mac's new public address even while idle.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        await MainActor.run { PushInbox.applyEndpoint(from: userInfo) }
        return .newData
    }

    // Show the banner even when the app is in the foreground.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        await MainActor.run { PushInbox.applyEndpoint(from: info) }
        // A new-model / update push may have changed the Mac's model catalog —
        // nudge open pickers to refetch even if the banner isn't tapped.
        if let type = info["type"] as? String, type == "update" {
            await MainActor.run { NotificationCenter.default.post(name: .celModelsChanged, object: nil) }
        }
        // Only chime in the foreground if the user opted in (Settings ▸ Notifications).
        // Off by default so a reply never blasts the AirPods while silent.
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if UserDefaults.standard.bool(forKey: NotificationSoundPrefs.enabledKey) {
            options.insert(.sound)
        }
        return options
    }

    // Route a tapped "update" push to the Updates tab.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        await MainActor.run { PushInbox.applyEndpoint(from: info) }
        if let type = info["type"] as? String, type == "update" {
            await MainActor.run {
                NotificationCenter.default.post(name: .celOpenUpdates, object: nil)
                NotificationCenter.default.post(name: .celModelsChanged, object: nil)
            }
        }
    }
}
