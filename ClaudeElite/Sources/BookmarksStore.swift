import SwiftUI
import Foundation

/// Persisted set of bookmarked ChatEvent ids. Shared across sessions so a
/// dedicated "Starred" pane can surface every favorited message.
@Observable
@MainActor
final class BookmarksStore {
    static let shared = BookmarksStore()

    private(set) var bookmarkedIds: Set<UUID> = []

    private let url: URL = {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("bookmarks.json")
    }()

    init() {
        if let data = try? Data(contentsOf: url),
           let arr = try? JSONDecoder().decode([UUID].self, from: data) {
            bookmarkedIds = Set(arr)
        }
    }

    func isBookmarked(_ id: UUID) -> Bool { bookmarkedIds.contains(id) }

    func toggle(_ id: UUID) {
        if bookmarkedIds.contains(id) {
            bookmarkedIds.remove(id)
        } else {
            bookmarkedIds.insert(id)
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Array(bookmarkedIds)) {
            try? data.write(to: url)
        }
    }
}
