import SwiftUI
import AppKit

/// Replaces the old "Stickers" tab: a full buddy-collection + customizer.
/// Left: collection grid. Right: preview, customizer (species / eye / hat /
/// shiny), stats, personality editor. Bottom: hatch + achievements row.
struct BuddyPanel: View {
    @Bindable var store = BuddyStore.shared
    @Bindable var stickers = StickerStore.shared
    @State private var hatching = false
    @State private var hatchProgress: Double = 0
    @State private var filterSpecies: BuddySpecies? = nil

    var body: some View {
        HStack(spacing: 0) {
            // ---------- Left: collection grid ----------
            VStack(spacing: 0) {
                HStack {
                    Text("Collection").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                    Text("\(store.collection.count)/\(BuddySpecies.allCases.count * 3)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                    Spacer()
                    Menu {
                        Button("All species") { filterSpecies = nil }
                        Divider()
                        ForEach(BuddySpecies.allCases) { s in
                            Button(s.displayName) { filterSpecies = s }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                            Text(filterSpecies?.displayName ?? "All").font(.system(size: 10))
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                    Button { hatchWithAnimation() } label: {
                        HStack(spacing: 3) { Image(systemName: "sparkles"); Text("Hatch") }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.claudeOrange.opacity(0.2))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider().overlay(Theme.divider)

                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2),
                              spacing: 6) {
                        ForEach(filteredCollection()) { c in
                            CompanionTile(
                                companion: c,
                                isActive: c.hatchedAt == store.active.hatchedAt
                                          && c.name == store.active.name,
                                onTap: { store.setActive(c) },
                                onDelete: { store.delete(c) }
                            )
                        }
                    }.padding(8)
                }
            }
            .frame(width: 340)
            .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            // ---------- Center: preview + customizer ----------
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    BuddyHero(store: store, hatching: hatching)

                    Group {
                        Text("Species").font(Font2.mono11).foregroundColor(Theme.dimText)
                        SpeciesGrid(bones: bindingBones())
                    }
                    Group {
                        Text("Eye").font(Font2.mono11).foregroundColor(Theme.dimText)
                        EyePicker(bones: bindingBones())
                    }
                    Group {
                        Text("Hat").font(Font2.mono11).foregroundColor(Theme.dimText)
                        HatPicker(bones: bindingBones())
                    }
                    Group {
                        HStack {
                            Toggle(isOn: bindingShiny()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "sparkle").foregroundColor(Theme.warning)
                                    Text("Shiny").font(.system(size: 11, weight: .semibold))
                                }
                            }.toggleStyle(.switch).controlSize(.small)
                            Spacer()
                            RarityPicker(bones: bindingBones())
                        }
                    }
                    Group {
                        Text("Stats").font(Font2.mono11).foregroundColor(Theme.dimText)
                        StatsEditor(bones: bindingBones())
                    }
                    Group {
                        Text("Name").font(Font2.mono11).foregroundColor(Theme.dimText)
                        NativeTextField(placeholder: "name", text: Binding(
                            get: { store.active.name }, set: { store.rename($0) }),
                            monospaced: true, fontSize: 13)
                            .frame(height: 24).padding(.horizontal, 6)
                            .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 4))
                        Text("Personality").font(Font2.mono11).foregroundColor(Theme.dimText)
                        MultilineComposer(text: Binding(
                            get: { store.active.personality },
                            set: { store.setPersonality($0) }),
                            placeholder: "how does your buddy behave?", onSubmit: {})
                            .frame(height: 70).background(Theme.surfaceBg)
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                    }

                    Divider().overlay(Theme.divider).padding(.vertical, 4)

                    HStack {
                        Image(systemName: "trophy.fill").foregroundColor(Color(hex: "E6B84C"))
                        Text("Trophies: \(stickers.achievements.filter(\.unlocked).count) / \(stickers.achievements.count)")
                            .font(Font2.mono11).foregroundColor(Theme.text)
                        Spacer()
                        Button {
                            NotificationCenter.default.post(
                                name: .navigateTo, object: nil,
                                userInfo: ["pane": "trophies"])
                        } label: {
                            Label("Open Trophies", systemImage: "arrow.up.right")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Theme.claudeOrange.opacity(0.15))
                                .foregroundColor(Theme.claudeOrange)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }.buttonStyle(.plain)
                    }
                }
                .padding(14)
            }
            .background(Theme.bg)
        }
    }

    // MARK: - helpers

    private func filteredCollection() -> [Companion] {
        if let sp = filterSpecies {
            return store.collection.filter { $0.bones.species == sp }
        }
        return store.collection
    }

    private func bindingBones() -> Binding<CompanionBones> {
        Binding(
            get: { store.active.bones },
            set: { store.update(bones: $0) }
        )
    }

    private func bindingShiny() -> Binding<Bool> {
        Binding(
            get: { store.active.bones.shiny },
            set: {
                var b = store.active.bones; b.shiny = $0; store.update(bones: b)
            }
        )
    }

    private func hatchWithAnimation() {
        hatching = true
        hatchProgress = 0
        Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { t in
            hatchProgress += 0.06
            if hatchProgress >= 1 {
                t.invalidate()
                BuddyStore.shared.hatch()
                hatching = false
            }
        }
    }
}

// MARK: - Hero preview

struct BuddyHero: View {
    @Bindable var store: BuddyStore
    let hatching: Bool
    @Bindable var led = LEDModeEngine.shared
    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                // Big sprite
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(LinearGradient(
                            colors: [Theme.terminalBg, Theme.surfaceBg],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(store.active.bones.rarity.color.opacity(0.5),
                                        lineWidth: 1.5))
                    VStack(alignment: .leading, spacing: 0) {
                        BuddyView(bones: store.active.bones, size: 20)
                            .opacity(hatching ? 0.3 : 1)
                            .overlay {
                                if hatching {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 32))
                                        .foregroundColor(Theme.claudeOrange)
                                        .shadow(color: Theme.claudeOrange, radius: 8)
                                }
                            }
                    }
                    .padding(14)
                }
                .frame(minWidth: 280, minHeight: 160)

                VStack(alignment: .leading, spacing: 6) {
                    Text(store.active.name)
                        .font(.system(size: 22, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    HStack(spacing: 6) {
                        Text(store.active.bones.rarity.stars)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(store.active.bones.rarity.color)
                        Text(store.active.bones.rarity.rawValue)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(store.active.bones.rarity.color)
                        if store.active.bones.shiny {
                            Text("✨ SHINY")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(Theme.warning)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Theme.warning.opacity(0.2))
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    HStack(spacing: 4) {
                        Text(store.active.bones.species.emoji)
                        Text(store.active.bones.species.displayName)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                        Text("·").foregroundColor(Theme.dimText)
                        Text(store.active.bones.eye.glyph)
                            .font(.system(size: 11, design: .monospaced))
                        Text(store.active.bones.eye.label)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                        Text("·").foregroundColor(Theme.dimText)
                        Text(store.active.bones.hat.label)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                    }
                    Text(store.active.personality)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(3)
                    Text("hatched \(RelativeDateTimeFormatter().localizedString(for: store.active.hatchedAt, relativeTo: Date()))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText.opacity(0.7))
                    Text("face: \(BuddySprites.face(store.active.bones))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                }
                Spacer()
            }
        }
    }
}

// MARK: - Species grid picker

struct SpeciesGrid: View {
    @Binding var bones: CompanionBones
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
            ForEach(BuddySpecies.allCases) { s in
                Button { bones.species = s } label: {
                    VStack(spacing: 2) {
                        Text(s.emoji).font(.system(size: 16))
                        Text(s.displayName)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(bones.species == s ? Theme.claudeOrange : Theme.dimText)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(bones.species == s
                                ? Theme.claudeOrange.opacity(0.15) : Theme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .stroke(bones.species == s ? Theme.claudeOrange : Theme.border,
                                lineWidth: bones.species == s ? 1.5 : 1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Eye picker

struct EyePicker: View {
    @Binding var bones: CompanionBones
    var body: some View {
        HStack(spacing: 4) {
            ForEach(BuddyEye.allCases) { eye in
                Button { bones.eye = eye } label: {
                    VStack(spacing: 3) {
                        Text(eye.glyph)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .foregroundColor(bones.eye == eye ? Theme.claudeOrange : Theme.text)
                        Text(eye.label).font(.system(size: 9))
                            .foregroundColor(bones.eye == eye ? Theme.claudeOrange : Theme.dimText)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(bones.eye == eye
                                ? Theme.claudeOrange.opacity(0.15) : Theme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .stroke(bones.eye == eye ? Theme.claudeOrange : Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Hat picker

struct HatPicker: View {
    @Binding var bones: CompanionBones
    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
            ForEach(BuddyHat.allCases) { h in
                Button { bones.hat = h } label: {
                    VStack(spacing: 2) {
                        if h == .none {
                            Text("(none)").font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.dimText).frame(height: 16)
                        } else {
                            Text(h.line.trimmingCharacters(in: .whitespaces))
                                .font(.system(size: 11, design: .monospaced))
                                .frame(height: 16)
                        }
                        Text(h.label).font(.system(size: 9))
                    }
                    .foregroundColor(bones.hat == h ? Theme.claudeOrange : Theme.text)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(bones.hat == h ? Theme.claudeOrange.opacity(0.15) : Theme.cardBg)
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .stroke(bones.hat == h ? Theme.claudeOrange : Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
        }
    }
}

struct RarityPicker: View {
    @Binding var bones: CompanionBones
    var body: some View {
        Menu {
            ForEach(BuddyRarity.allCases) { r in
                Button { bones.rarity = r } label: {
                    HStack { Text(r.stars); Text(r.rawValue) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(bones.rarity.stars).foregroundColor(bones.rarity.color)
                Text(bones.rarity.rawValue)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(bones.rarity.color)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(bones.rarity.color.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .menuStyle(.borderlessButton).fixedSize()
    }
}

// MARK: - Stats editor

struct StatsEditor: View {
    @Binding var bones: CompanionBones
    var body: some View {
        VStack(spacing: 4) {
            ForEach(BuddyStat.allCases) { stat in
                HStack(spacing: 6) {
                    Image(systemName: stat.icon).foregroundColor(Theme.claudeOrange).frame(width: 16)
                    Text(stat.rawValue)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .frame(width: 100, alignment: .leading)
                        .foregroundColor(Theme.text)
                    let val = Double(bones.stats[stat.rawValue] ?? 0)
                    Slider(value: Binding(
                        get: { val },
                        set: { new in
                            var s = bones.stats; s[stat.rawValue] = Int(new); bones.stats = s
                        }), in: 0...10, step: 1)
                    Text("\(Int(val))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(Theme.claudeOrange)
                        .frame(width: 20, alignment: .trailing)
                }
            }
        }
    }
}

// MARK: - Tile in the collection grid

struct CompanionTile: View {
    let companion: Companion
    let isActive: Bool
    let onTap: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                VStack(alignment: .leading, spacing: 0) {
                    BuddyView(bones: companion.bones, size: 10, animate: false)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
                .padding(6)
                .background(Theme.terminalBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                if hovering {
                    Button(action: onDelete) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.error.opacity(0.9))
                            .background(Circle().fill(.black.opacity(0.5)))
                    }.buttonStyle(.plain).padding(4)
                }
            }
            HStack(spacing: 4) {
                Text(companion.name)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(isActive ? Theme.claudeOrange : Theme.text)
                    .lineLimit(1)
                Text(companion.bones.rarity.stars)
                    .font(.system(size: 9)).foregroundColor(companion.bones.rarity.color)
                if companion.bones.shiny {
                    Text("✨").font(.system(size: 9))
                }
                Spacer()
            }
        }
        .padding(4)
        .background(isActive ? Theme.claudeOrange.opacity(0.1) : Color.clear)
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(isActive ? Theme.claudeOrange : Theme.border,
                    lineWidth: isActive ? 1.5 : 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering = $0 }
    }
}
