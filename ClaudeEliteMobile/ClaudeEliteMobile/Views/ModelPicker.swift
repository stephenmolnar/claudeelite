import SwiftUI

// MARK: - Quick model picker (twin of the Mac chat header's model pill)

/// Family accent colors, matching the Mac's `ClaudeModel.color`.
func modelFamilyColor(_ family: String?) -> Color {
    switch family {
    case "mythos": return Color(red: 0.898, green: 0.706, blue: 0.255)   // #E5B441
    case "opus":   return Theme.accent
    case "sonnet": return Color(red: 0.612, green: 0.490, blue: 0.922)   // #9C7DEB
    case "haiku":  return Color(red: 0.369, green: 0.788, blue: 0.827)   // #5EC9D3
    case "guest":  return Color(red: 0.373, green: 0.710, blue: 0.420)   // Theme.ok
    default:       return Theme.textSecondary
    }
}

/// A tappable pill showing the model currently driving a thread; opens a menu
/// of Claude models grouped by family plus the guest-agent registry — the same
/// catalog and behavior as the Mac's quick picker (picking a Claude model
/// clears any guest override). The switch applies on the thread's next turn.
struct ModelPickerMenu: View {
    @Environment(MacLink.self) private var link
    let sessionId: String
    var model: String?
    var modelDisplay: String?
    var modelFamily: String?
    var guestModelKey: String?
    var onChanged: ((ModelSetResult) -> Void)? = nil

    @State private var catalog: ModelsResponse?
    @State private var switching = false
    /// Holds the freshly-picked identity until the next poll's props confirm it,
    /// so the pill updates instantly instead of waiting a poll cycle.
    @State private var justPicked: ModelSetResult?

    private var shownDisplay: String {
        justPicked?.modelDisplay ?? modelDisplay ?? model ?? "Model"
    }
    private var shownFamily: String? {
        justPicked?.modelFamily ?? modelFamily
    }
    private var currentModelId: String? {
        justPicked?.model ?? model
    }
    private var currentGuestKey: String {
        justPicked?.guestModelKey ?? guestModelKey ?? ""
    }
    /// Brand of whatever's driving the thread — for the pill's logo + color.
    private var brand: ModelBrand {
        ModelBrand.detect(
            providerId: currentGuestKey.components(separatedBy: ":").first ?? "",
            modelId: currentGuestKey.isEmpty ? (currentModelId ?? "") : currentGuestKey)
    }
    /// Guest models tint by their real brand color (Qwen purple, etc.) instead
    /// of one generic green; Claude models keep their family color.
    private var pillColor: Color {
        if !currentGuestKey.isEmpty, brand.pathD != nil { return brand.brandColor }
        return modelFamilyColor(shownFamily)
    }

    var body: some View {
        Menu {
            if let catalog {
                let families = catalog.families ?? ["mythos", "opus", "sonnet", "haiku"]
                ForEach(families, id: \.self) { fam in
                    let members = catalog.models.filter { $0.family == fam }
                    if !members.isEmpty {
                        Section(fam.capitalized) {
                            ForEach(members) { m in
                                Button {
                                    pick(model: m.id)
                                } label: {
                                    if m.id == currentModelId && currentGuestKey.isEmpty {
                                        Label(m.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(m.displayName)
                                    }
                                }
                            }
                        }
                    }
                }
                if !catalog.guests.isEmpty {
                    Section("Guest agents") {
                        ForEach(catalog.guests) { g in
                            Button {
                                pick(guest: g.key)
                            } label: {
                                if g.key == currentGuestKey {
                                    Label(g.displayName, systemImage: "checkmark")
                                } else {
                                    Text(g.displayName)
                                }
                            }
                        }
                    }
                }
            } else {
                Text("Loading models…")
            }
        } label: {
            HStack(spacing: 4) {
                if switching {
                    ProgressView().controlSize(.mini).tint(pillColor)
                } else if brand.pathD != nil {
                    // Real brand mark (Qwen, Llama, …) instead of the generic
                    // cpu/sparkles glyph.
                    ModelBrandLogo(brand: brand, accent: pillColor, size: 11)
                } else {
                    Image(systemName: currentGuestKey.isEmpty ? "cpu" : "sparkles")
                        .font(.system(size: 9))
                }
                Text(shownDisplay)
                    .font(.caption2.monospaced())
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 7))
            }
            .foregroundStyle(pillColor)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.surfaceRaised, in: Capsule())
        }
        .disabled(switching)
        .task { await loadCatalog() }
        .onChange(of: modelDisplay) { _, _ in justPicked = nil }   // poll caught up
        .onChange(of: sessionId) { _, _ in justPicked = nil }
        // A new-model push (or a foreground) can add a model to the Mac's picker;
        // refetch so it appears here too, without waiting for a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: .celModelsChanged)) { _ in
            Task { await reloadCatalog() }
        }
    }

    private func loadCatalog() async {
        guard catalog == nil else { return }
        catalog = try? await link.fetchModels()
    }

    private func reloadCatalog() async {
        if let fresh = try? await link.fetchModels() { catalog = fresh }
    }

    private func pick(model: String? = nil, guest: String? = nil) {
        guard !switching else { return }
        switching = true
        Task {
            defer { switching = false }
            do {
                let result = try await link.setThreadModel(sessionId: sessionId, model: model, guest: guest)
                justPicked = result
                onChanged?(result)
            } catch {
                // Leave the pill as-is; the next poll shows the real state.
            }
        }
    }
}
