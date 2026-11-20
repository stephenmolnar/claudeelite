import SwiftUI
import Foundation

/// Emoji / tag reactions on any ChatEvent. Separate from BookmarksStore
/// because "star" is the primary bookmark (drives the Starred pane) while
/// these are secondary tags for flagging messages as "needs fix", etc.
@Observable
@MainActor
final class ReactionsStore {
    static let shared = ReactionsStore()

    /// The full palette users can pick from on the hover shelf. Order here
    /// determines display order.
    struct Kind: Hashable {
        let key: String
        let emoji: String
        let label: String
    }

    static let palette: [Kind] = [
        .init(key: "star",      emoji: "⭐", label: "Star"),
        .init(key: "heart",     emoji: "❤️", label: "Heart"),
        .init(key: "thumbs_up", emoji: "👍", label: "Thumbs up"),
        .init(key: "important", emoji: "❗", label: "Important"),
        .init(key: "needs_fix", emoji: "🛠️", label: "Needs fix"),
        .init(key: "bookmark",  emoji: "🔖", label: "Bookmark"),
    ]

    /// Event id → set of reaction keys on that event.
    private(set) var reactions: [UUID: Set<String>] = [:]

    private let url: URL = {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("reactions.json")
    }()

    init() {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([UUID: [String]].self, from: data) {
            for (id, arr) in decoded { reactions[id] = Set(arr) }
        }
    }

    func has(_ key: String, on id: UUID) -> Bool { reactions[id]?.contains(key) ?? false }

    func keys(on id: UUID) -> [String] {
        let set = reactions[id] ?? []
        // Return in palette order so UI is stable.
        return Self.palette.map(\.key).filter { set.contains($0) }
    }

    func toggle(_ key: String, on id: UUID) {
        var set = reactions[id] ?? []
        if set.contains(key) { set.remove(key) } else { set.insert(key) }
        if set.isEmpty { reactions.removeValue(forKey: id) } else { reactions[id] = set }
        save()
    }

    /// Every event id that carries at least one reaction key.
    func ids(withAny keys: [String]) -> Set<UUID> {
        var out: Set<UUID> = []
        for (id, s) in reactions where !s.isDisjoint(with: keys) { out.insert(id) }
        return out
    }

    private func save() {
        var dict: [UUID: [String]] = [:]
        for (id, s) in reactions { dict[id] = Array(s) }
        if let data = try? JSONEncoder().encode(dict) {
            try? data.write(to: url)
        }
    }
}
