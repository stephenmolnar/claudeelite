import SwiftUI

// MARK: - Trophy store (what used to be "stickers" — separate concept from the
// /stickers slash command, which orders real Sticker Mule merch.)

@MainActor
@Observable final class StickerStore {
    static let shared = StickerStore()

    enum Tier: String, Codable, CaseIterable {
        case bronze, silver, gold, platinum, rainbow
        var color: Color {
            switch self {
            case .bronze:   return Color(hex: "C87F4A")
            case .silver:   return Color(hex: "B7BEC9")
            case .gold:     return Color(hex: "E6B84C")
            case .platinum: return Color(hex: "9CD7E0")
            case .rainbow:  return Theme.claudeOrange // rendered as a gradient
            }
        }
        var label: String { rawValue.capitalized }
    }

    struct Achievement: Identifiable, Codable, Equatable {
        var id: String
        var title: String
        var flavor: String       // fun one-liner shown on the card
        var emoji: String
        var tier: Tier
        var target: Int          // progress target (1 = boolean-like)
        var progress: Int = 0
        var unlocked: Bool = false
        var unlockedAt: Date?
        var secret: Bool = false // hidden until unlocked

        var isProgress: Bool { target > 1 }
        var pct: Double { target <= 1 ? (unlocked ? 1 : 0) : min(1, Double(progress) / Double(target)) }
    }

    var achievements: [Achievement] = []

    /// Set when the most recent unlock fired — used by the UI to run a
    /// confetti animation. Cleared after the animation completes.
    var justUnlocked: Achievement?

    private var path: String {
        DemoMode.supportRoot
            .appendingPathComponent("trophies.json").path
    }

    init() {
        load()
        seed()
    }

    // MARK: - Seeds

    private func seed() {
        let defaults: [Achievement] = [
            // bronze — "hello world" stuff
            .init(id: "first_message", title: "Hello, world",
                  flavor: "You said hi to Claude.", emoji: "👋", tier: .bronze, target: 1),
            .init(id: "first_tool", title: "Tool time",
                  flavor: "Claude ran a tool for you.", emoji: "🔧", tier: .bronze, target: 1),
            .init(id: "first_file_edit", title: "Scribe",
                  flavor: "Claude edited its first file.", emoji: "📝", tier: .bronze, target: 1),
            .init(id: "first_bash", title: "Shelled",
                  flavor: "Ran your first Bash command.", emoji: "🐚", tier: .bronze, target: 1),
            .init(id: "first_read", title: "Scholar",
                  flavor: "Claude read its first file.", emoji: "📖", tier: .bronze, target: 1),
            .init(id: "first_grep", title: "Needlestacker",
                  flavor: "First grep through your code.", emoji: "🔍", tier: .bronze, target: 1),
            .init(id: "first_web", title: "Off-chain",
                  flavor: "First WebFetch / WebSearch.", emoji: "🌐", tier: .bronze, target: 1),

            // silver — volume + habits
            .init(id: "bash_10", title: "Bash brigade",
                  flavor: "10 Bash commands in one session.", emoji: "💻", tier: .silver, target: 10),
            .init(id: "edits_25", title: "Prolific",
                  flavor: "25 file edits across all sessions.", emoji: "✏️", tier: .silver, target: 25),
            .init(id: "tokens_100k", title: "Kilotoken",
                  flavor: "100K total input tokens used.", emoji: "🪙", tier: .silver, target: 100_000),
            .init(id: "skills_5", title: "Skilled",
                  flavor: "5 personal skills created.", emoji: "✨", tier: .silver, target: 5),
            .init(id: "messages_100", title: "Chatterbox",
                  flavor: "100 user messages across sessions.", emoji: "💬", tier: .silver, target: 100),
            .init(id: "floating_3", title: "Triple threat",
                  flavor: "3 floating terminals open at once.", emoji: "🪟", tier: .silver, target: 3),
            .init(id: "mcp_on", title: "Connected",
                  flavor: "Authenticated your first MCP server.", emoji: "🛰️", tier: .silver, target: 1),
            .init(id: "hooks_on", title: "Hooked",
                  flavor: "Configured a hook.", emoji: "🪝", tier: .silver, target: 1),
            .init(id: "cron_on", title: "Autopilot",
                  flavor: "Scheduled a cron trigger.", emoji: "⏰", tier: .silver, target: 1),
            .init(id: "agents_2", title: "Delegator",
                  flavor: "Created 2 custom agents.", emoji: "👥", tier: .silver, target: 2),

            // gold — serious usage
            .init(id: "bash_100", title: "Bash master",
                  flavor: "100 Bash commands. RIP your shell history.", emoji: "🧙", tier: .gold, target: 100),
            .init(id: "tokens_1m", title: "Megatoken",
                  flavor: "1M total input tokens.", emoji: "🚀", tier: .gold, target: 1_000_000),
            .init(id: "spent_1", title: "Capitalist",
                  flavor: "Crossed $1 in session cost.", emoji: "💵", tier: .gold, target: 1),
            .init(id: "sessions_25", title: "Regular",
                  flavor: "25 sessions started.", emoji: "🗓️", tier: .gold, target: 25),
            .init(id: "floating_5", title: "Window wizard",
                  flavor: "5 floating terminals open at once.", emoji: "🪄", tier: .gold, target: 5),
            .init(id: "search_10", title: "Archaeologist",
                  flavor: "10 full-text searches.", emoji: "🗺️", tier: .gold, target: 10),
            .init(id: "opus_1m", title: "Infinity context",
                  flavor: "Ran Opus in 1M context mode.", emoji: "♾️", tier: .gold, target: 1),
            .init(id: "plan_mode", title: "Planner",
                  flavor: "Ran a session in plan mode.", emoji: "🗂️", tier: .gold, target: 1),
            .init(id: "worktree", title: "Branch out",
                  flavor: "Used --worktree on a session.", emoji: "🌳", tier: .gold, target: 1),
            .init(id: "buddy_hatched", title: "Hatchling",
                  flavor: "Hatched a new buddy.", emoji: "🥚", tier: .gold, target: 1),

            // platinum — power user
            .init(id: "tokens_10m", title: "Overclocker",
                  flavor: "10M total input tokens. Your CFO waves.", emoji: "⚡", tier: .platinum, target: 10_000_000),
            .init(id: "bash_1000", title: "Terminal overlord",
                  flavor: "1,000 Bash commands total.", emoji: "👑", tier: .platinum, target: 1000),
            .init(id: "sessions_100", title: "Veteran",
                  flavor: "100 sessions. A seasoned operator.", emoji: "🎖️", tier: .platinum, target: 100),
            .init(id: "led_rgb", title: "RGB enjoyer",
                  flavor: "Turned on RGB LED mode. Sparkle sparkle.", emoji: "🌈", tier: .platinum, target: 1),
            .init(id: "spent_25", title: "Big spender",
                  flavor: "Crossed $25 in total cost.", emoji: "💰", tier: .platinum, target: 25),
            .init(id: "buddy_shiny", title: "Shiny hunter",
                  flavor: "Hatched a shiny buddy.", emoji: "✨", tier: .platinum, target: 1),
            .init(id: "buddy_legendary", title: "Legendary whisperer",
                  flavor: "Hatched a legendary buddy. 1-in-100.", emoji: "🏆", tier: .platinum, target: 1),

            // rainbow — secret/whimsy
            .init(id: "buddy_pet", title: "Best friends",
                  flavor: "Pet your buddy for the first time.", emoji: "🤗", tier: .rainbow, target: 1, secret: true),
            .init(id: "night_owl", title: "Night owl",
                  flavor: "Used Claude between 2am–5am.", emoji: "🦉", tier: .rainbow, target: 1, secret: true),
            .init(id: "rapidfire", title: "Rapid-fire",
                  flavor: "Sent 5 prompts in 60 seconds.", emoji: "🔥", tier: .rainbow, target: 1, secret: true),
            .init(id: "long_session", title: "Marathon",
                  flavor: "A single session with 100+ turns.", emoji: "🏃", tier: .rainbow, target: 1, secret: true),
            .init(id: "stickers_ordered", title: "Merch acquired",
                  flavor: "Opened the /stickers order page.", emoji: "🏷️", tier: .rainbow, target: 1, secret: true),
            .init(id: "clawd_seen", title: "Eyes on Clawd",
                  flavor: "Spotted the mascot on the launcher.", emoji: "👀", tier: .rainbow, target: 1, secret: true),
            .init(id: "config_maxed", title: "Tinkerer",
                  flavor: "Flipped every flag in the config panel.", emoji: "🎛️", tier: .rainbow, target: 1, secret: true),
            .init(id: "all_tabs", title: "Tour guide",
                  flavor: "Visited every nav tab in one session.", emoji: "🧭", tier: .rainbow, target: 1, secret: true),
        ]
        for a in defaults {
            if !achievements.contains(where: { $0.id == a.id }) {
                achievements.append(a)
            }
        }
        save()
    }

    // MARK: - Unlock / progress

    func unlock(_ id: String) {
        guard let i = achievements.firstIndex(where: { $0.id == id }) else { return }
        guard !achievements[i].unlocked else { return }
        achievements[i].unlocked = true
        achievements[i].progress = max(achievements[i].progress, achievements[i].target)
        achievements[i].unlockedAt = Date()
        justUnlocked = achievements[i]
        save()
        // Clear the flash after 2.5s so the confetti disappears but the unlock sticks.
        let snapshot = achievements[i]
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if justUnlocked?.id == snapshot.id { justUnlocked = nil }
        }
    }

    /// Increment a counter-style achievement. Unlocks automatically when the target is reached.
    func progress(_ id: String, by amount: Int = 1) {
        guard let i = achievements.firstIndex(where: { $0.id == id }) else { return }
        guard !achievements[i].unlocked else { return }
        achievements[i].progress += amount
        if achievements[i].progress >= achievements[i].target {
            unlock(id)
        } else {
            save()
        }
    }

    /// Absolute-set progress (for lifetime counters like token totals).
    func setProgress(_ id: String, to value: Int) {
        guard let i = achievements.firstIndex(where: { $0.id == id }) else { return }
        guard !achievements[i].unlocked else { return }
        achievements[i].progress = max(achievements[i].progress, value)
        if achievements[i].progress >= achievements[i].target {
            unlock(id)
        } else {
            save()
        }
    }

    // MARK: - IO

    private func load() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let a = try? JSONDecoder().decode([Achievement].self, from: d) else { return }
        achievements = a
    }
    private func save() {
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(achievements) {
            try? d.write(to: URL(fileURLWithPath: path))
        }
    }
}

// MARK: - Trophies nav pane

struct TrophiesPanel: View {
    @Bindable var store = StickerStore.shared
    @State private var filter = ""
    @State private var tierFilter: StickerStore.Tier? = nil
    @State private var hideLocked = false

    private var tally: (unlocked: Int, total: Int, pct: Double) {
        let unlocked = store.achievements.filter(\.unlocked).count
        let total = store.achievements.count
        return (unlocked, total, total > 0 ? Double(unlocked) / Double(total) : 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider().overlay(Theme.divider)

            filterBar
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(filteredAchievements()) { a in
                        AchievementCard(achievement: a)
                    }
                }
                .padding(14)
            }
        }
        .background(Theme.bg)
        .overlay(alignment: .top) {
            if let a = store.justUnlocked {
                UnlockToast(achievement: a)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 12)
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: store.justUnlocked)
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "trophy.fill")
                .font(.system(size: 18))
                .foregroundStyle(LinearGradient(
                    colors: [Color(hex: "E6B84C"), Theme.claudeOrange],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
            Text("Trophies")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.text)
            Text("\(tally.unlocked) / \(tally.total)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(Theme.dimText)

            Spacer()

            // Overall completion bar
            HStack(spacing: 6) {
                Text("\(Int(tally.pct * 100))%")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.claudeOrange)
                    .frame(width: 36, alignment: .trailing)
                ProgressView(value: tally.pct)
                    .tint(Theme.claudeOrange)
                    .frame(width: 180)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    @ViewBuilder private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10)).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "search trophies", text: $filter, monospaced: true)
                .frame(height: 20)

            Spacer(minLength: 12)

            Button { tierFilter = nil } label: {
                tierChip(label: "All", color: Theme.dimText, selected: tierFilter == nil)
            }.buttonStyle(.plain)
            ForEach(StickerStore.Tier.allCases, id: \.rawValue) { t in
                Button { tierFilter = (tierFilter == t ? nil : t) } label: {
                    tierChip(label: t.label, color: t.color, selected: tierFilter == t)
                }.buttonStyle(.plain)
            }

            Toggle(isOn: $hideLocked) {
                Text("hide locked").font(.system(size: 10))
            }
            .toggleStyle(.switch).controlSize(.mini)
        }
    }

    private func tierChip(label: String, color: Color, selected: Bool) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(selected ? color.opacity(0.3) : Theme.cardBg)
            .foregroundColor(selected ? color : Theme.dimText)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(selected ? color : .clear, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private func filteredAchievements() -> [StickerStore.Achievement] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return store.achievements.filter { a in
            if let t = tierFilter, a.tier != t { return false }
            if hideLocked && !a.unlocked { return false }
            if q.isEmpty { return true }
            return a.title.lowercased().contains(q)
                || a.flavor.lowercased().contains(q)
                || a.emoji.contains(q)
        }
        .sorted {
            if $0.unlocked != $1.unlocked { return $0.unlocked && !$1.unlocked }
            return tierOrder($0.tier) < tierOrder($1.tier)
        }
    }

    private func tierOrder(_ t: StickerStore.Tier) -> Int {
        switch t {
        case .rainbow:  return 0
        case .platinum: return 1
        case .gold:     return 2
        case .silver:   return 3
        case .bronze:   return 4
        }
    }
}

// MARK: - Individual cards

struct AchievementCard: View {
    let achievement: StickerStore.Achievement
    @State private var hovering = false

    private var secretAndLocked: Bool { achievement.secret && !achievement.unlocked }

    var body: some View {
        VStack(spacing: 6) {
            // Emoji badge on a tier-tinted medallion
            ZStack {
                Circle()
                    .fill(medallionFill)
                    .frame(width: 64, height: 64)
                    .overlay(Circle().stroke(achievement.tier.color.opacity(achievement.unlocked ? 0.8 : 0.3), lineWidth: 2))
                    .shadow(color: achievement.unlocked ? achievement.tier.color.opacity(0.5) : .clear, radius: 6)

                Text(secretAndLocked ? "?" : achievement.emoji)
                    .font(.system(size: 30))
                    .saturation(achievement.unlocked ? 1 : 0)
                    .opacity(achievement.unlocked ? 1 : 0.35)
                    .scaleEffect(hovering && achievement.unlocked ? 1.12 : 1)
                    .animation(.spring(response: 0.25, dampingFraction: 0.5), value: hovering)
            }

            Text(secretAndLocked ? "???" : achievement.title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(achievement.unlocked ? achievement.tier.color : Theme.dimText)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Text(secretAndLocked ? "Discover this trophy to reveal it." : achievement.flavor)
                .font(.system(size: 9))
                .foregroundColor(Theme.dimText)
                .multilineTextAlignment(.center)
                .lineLimit(3)

            if achievement.isProgress && !achievement.unlocked {
                VStack(spacing: 2) {
                    ProgressView(value: achievement.pct)
                        .tint(achievement.tier.color)
                    Text("\(format(achievement.progress)) / \(format(achievement.target))")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }.padding(.top, 2)
            }

            HStack(spacing: 3) {
                if achievement.unlocked, let ts = achievement.unlockedAt {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundColor(achievement.tier.color)
                        .font(.system(size: 8))
                    Text(RelativeDateTimeFormatter().localizedString(for: ts, relativeTo: Date()))
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                } else {
                    Text(achievement.tier.label.uppercased())
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(achievement.tier.color.opacity(0.7))
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 180)
        .padding(12)
        .background(cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(achievement.unlocked ? achievement.tier.color.opacity(0.5) : Theme.border,
                    lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
    }

    private var medallionFill: some ShapeStyle {
        if !achievement.unlocked {
            return AnyShapeStyle(Theme.cardBg)
        }
        if achievement.tier == .rainbow {
            return AnyShapeStyle(LinearGradient(
                colors: [Color(hex: "FF6B6B"), Color(hex: "F9CA24"),
                         Color(hex: "6FCF97"), Color(hex: "4DB6FF"),
                         Color(hex: "9C7DEB"), Color(hex: "FF6B6B")],
                startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(RadialGradient(
            colors: [achievement.tier.color.opacity(0.5), achievement.tier.color.opacity(0.15)],
            center: .center, startRadius: 4, endRadius: 40))
    }

    private var cardBackground: some ShapeStyle {
        if achievement.unlocked {
            return AnyShapeStyle(LinearGradient(
                colors: [achievement.tier.color.opacity(0.12), Theme.cardBg],
                startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(Theme.cardBg)
    }

    private func format(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

// MARK: - Unlock toast (shown globally when something unlocks)

struct UnlockToast: View {
    let achievement: StickerStore.Achievement
    @State private var pop = false
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                // Confetti dots behind the medallion
                ForEach(0..<12, id: \.self) { i in
                    Circle()
                        .fill(confettiColor(i))
                        .frame(width: 6, height: 6)
                        .offset(confettiOffset(i))
                        .opacity(pop ? 0 : 1)
                        .scaleEffect(pop ? 0.3 : 1)
                        .animation(.easeOut(duration: 1.0).delay(Double(i) * 0.02), value: pop)
                }
                Circle()
                    .fill(achievement.tier.color.opacity(0.3))
                    .frame(width: 48, height: 48)
                Text(achievement.emoji).font(.system(size: 26))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("TROPHY UNLOCKED · \(achievement.tier.label.uppercased())")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(achievement.tier.color)
                Text(achievement.title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(achievement.flavor)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
        }
        .padding(12)
        .frame(minWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.panelBg)
                .shadow(color: achievement.tier.color.opacity(0.6), radius: 16)
        )
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(achievement.tier.color, lineWidth: 1.5))
        .onAppear { withAnimation { pop = true } }
    }

    private func confettiColor(_ i: Int) -> Color {
        [Color.red, .orange, .yellow, .green, .blue, .purple].rotated(by: i)[0]
    }
    private func confettiOffset(_ i: Int) -> CGSize {
        let angle = Double(i) * (.pi * 2 / 12)
        let r: Double = pop ? 40 : 0
        return CGSize(width: cos(angle) * r, height: sin(angle) * r)
    }
}

private extension Array {
    func rotated(by n: Int) -> Array {
        guard !isEmpty else { return self }
        let k = ((n % count) + count) % count
        return Array(self[k...] + self[..<k])
    }
}

// MARK: - Floating buddy widget (uses the real BuddyStore active companion)

struct BuddyWidget: View {
    @Bindable var led = LEDModeEngine.shared
    @Bindable var store = BuddyStore.shared
    @State private var bounce: CGFloat = 0

    var body: some View {
        VStack(spacing: 4) {
            BuddyView(bones: store.active.bones, size: 14)
                .offset(y: bounce)
                .onTapGesture { StickerStore.shared.unlock("buddy_pet") }
            Text(store.active.name)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.claudeOrange)
            Text(store.active.bones.rarity.stars)
                .font(.system(size: 9)).foregroundColor(store.active.bones.rarity.color)
        }
        .padding(12)
        .background(Theme.terminalBg)
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(led.modulatedAccent().opacity(0.6 + 0.4 * led.energy), lineWidth: 1.5))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: led.modulatedAccent().opacity(0.3 + 0.4 * led.energy),
                radius: 8 + 16 * led.energy)
        .onAppear {
            Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in
                withAnimation(.easeInOut(duration: 0.35)) { bounce = -3 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    withAnimation(.easeInOut(duration: 0.35)) { bounce = 0 }
                }
            }
        }
    }
}
