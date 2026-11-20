import Foundation
import SwiftUI

/// Rate-based and lifetime-counter trophy tracker. Watches events that need
/// more than a single-shot unlock — rapidfire prompts, bash totals, nav
/// completion, etc. Persists lifetime counters so they survive relaunch.
@MainActor
@Observable final class AchievementTracker {
    static let shared = AchievementTracker()

    var lifetimeMessages: Int = 0
    var lifetimeBashCalls: Int = 0
    var lifetimeSessions: Int = 0
    var lifetimeSearches: Int = 0
    var recentMessageTimes: [Date] = []
    var visitedPanes: Set<String> = []

    private var path: String {
        DemoMode.supportRoot
            .appendingPathComponent("achievements.json").path
    }

    private struct Persisted: Codable {
        var lifetimeMessages: Int
        var lifetimeBashCalls: Int
        var lifetimeSessions: Int
        var lifetimeSearches: Int
    }

    init() { load() }

    func noteUserMessage() {
        lifetimeMessages += 1
        StickerStore.shared.setProgress("messages_100", to: lifetimeMessages)

        let now = Date()
        recentMessageTimes.append(now)
        recentMessageTimes = recentMessageTimes.filter { now.timeIntervalSince($0) <= 60 }
        if recentMessageTimes.count >= 5 {
            StickerStore.shared.unlock("rapidfire")
        }
        save()
    }

    func noteBash() {
        lifetimeBashCalls += 1
        StickerStore.shared.setProgress("bash_100", to: lifetimeBashCalls)
        StickerStore.shared.setProgress("bash_1000", to: lifetimeBashCalls)
        save()
    }

    func noteNewSession() {
        lifetimeSessions += 1
        StickerStore.shared.setProgress("sessions_25", to: lifetimeSessions)
        StickerStore.shared.setProgress("sessions_100", to: lifetimeSessions)
        save()
    }

    func noteSearch() {
        lifetimeSearches += 1
        StickerStore.shared.setProgress("search_10", to: lifetimeSearches)
        save()
    }

    func notePaneVisit(_ pane: String) {
        visitedPanes.insert(pane)
        // All the nav tabs except "chat" (you're always there) gives you the prize.
        let required: Set<String> = [
            "mcp","agents","hooks","memory","usage","plugins","doctor","schedule",
            "statusline","keybindings","worktrees","buddy","trophies"
        ]
        if visitedPanes.isSuperset(of: required) {
            StickerStore.shared.unlock("all_tabs")
        }
    }

    func noteLEDMode(_ mode: LEDModeEngine.Mode) {
        if mode == .rgb { StickerStore.shared.unlock("led_rgb") }
    }

    func noteFloatingCount(_ n: Int) {
        if n >= 3 { StickerStore.shared.progress("floating_3", by: 1) }
        if n >= 5 { StickerStore.shared.unlock("floating_5") }
    }

    func noteBuddyHatched(rarity: BuddyRarity, shiny: Bool) {
        StickerStore.shared.unlock("buddy_hatched")
        if shiny { StickerStore.shared.unlock("buddy_shiny") }
        if rarity == .legendary { StickerStore.shared.unlock("buddy_legendary") }
    }

    private func load() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let p = try? JSONDecoder().decode(Persisted.self, from: d) else { return }
        lifetimeMessages = p.lifetimeMessages
        lifetimeBashCalls = p.lifetimeBashCalls
        lifetimeSessions = p.lifetimeSessions
        lifetimeSearches = p.lifetimeSearches
    }

    private func save() {
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = Persisted(
            lifetimeMessages: lifetimeMessages,
            lifetimeBashCalls: lifetimeBashCalls,
            lifetimeSessions: lifetimeSessions,
            lifetimeSearches: lifetimeSearches
        )
        if let d = try? JSONEncoder().encode(p) {
            try? d.write(to: URL(fileURLWithPath: path))
        }
    }
}
