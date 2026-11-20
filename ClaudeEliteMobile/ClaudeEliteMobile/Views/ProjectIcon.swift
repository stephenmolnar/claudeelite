import SwiftUI

/// In-memory cache of fetched project icons, keyed by project id, so scrolling
/// and collapsing/expanding groups never refetches the same PNG.
@Observable
@MainActor
final class ProjectIconCache {
    static let shared = ProjectIconCache()
    private var images: [String: UIImage] = [:]
    private var inflight: Set<String> = []

    func cached(_ id: String) -> UIImage? { images[id] }

    func icon(for id: String, link: MacLink) async -> UIImage? {
        if let img = images[id] { return img }
        guard !inflight.contains(id) else { return nil }
        inflight.insert(id)
        defer { inflight.remove(id) }
        if let data = try? await link.fetchProjectIcon(id: id),
           let img = UIImage(data: data) {
            images[id] = img
            return img
        }
        return nil
    }
}

/// Renders a project's Finder folder/app icon (mirroring the Mac sidebar's
/// ProjectIconBadge). Falls back to a colored initials tile while loading or
/// when the project has no resolvable icon.
struct ProjectIconView: View {
    @Environment(MacLink.self) private var link
    let projectId: String
    let colorHex: String?
    let name: String
    var size: CGFloat = 28

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(
                        LinearGradient(colors: [color, color.opacity(0.7)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                Text(initial)
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .task(id: projectId) {
            if let cached = ProjectIconCache.shared.cached(projectId) {
                image = cached
            } else {
                image = await ProjectIconCache.shared.icon(for: projectId, link: link)
            }
        }
    }

    private var color: Color {
        guard let colorHex else { return Theme.accent }
        return Color(hex: colorHex) ?? Theme.accent
    }

    private var initial: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return "·" }
        return String(first).uppercased()
    }
}
