import SwiftUI

@MainActor
@Observable final class KeybindingsStore {
    static let shared = KeybindingsStore()

    struct Binding2: Identifiable, Codable, Equatable {
        var id: UUID = UUID()
        var action: String
        var chord: String
    }

    var bindings: [Binding2] = []

    private let path: String = {
        DemoMode.claudeHome("keybindings.json")
    }()

    init() { load() }

    func load() {
        bindings.removeAll()
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { seedDefaults(); return }
        if let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let arr = o["bindings"] as? [[String: String]] {
                bindings = arr.compactMap {
                    guard let a = $0["action"], let c = $0["chord"] else { return nil }
                    return Binding2(action: a, chord: c)
                }
            } else {
                // Flat map { action: chord }
                for (k, v) in o {
                    if let s = v as? String {
                        bindings.append(Binding2(action: k, chord: s))
                    }
                }
            }
        }
        if bindings.isEmpty { seedDefaults() }
    }

    private func seedDefaults() {
        bindings = [
            .init(action: "submit", chord: "return"),
            .init(action: "newline", chord: "shift+return"),
            .init(action: "cancelTurn", chord: "escape"),
            .init(action: "openCommandPalette", chord: "cmd+k"),
            .init(action: "newSession", chord: "cmd+n"),
            .init(action: "search", chord: "cmd+f"),
            .init(action: "popOutWidget", chord: "cmd+shift+w"),
            .init(action: "toggleConfig", chord: "cmd+comma"),
            .init(action: "cycleModel", chord: "cmd+m"),
        ]
    }

    func save() {
        let arr = bindings.map { ["action": $0.action, "chord": $0.chord] }
        let obj: [String: Any] = ["bindings": arr]
        let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        try? d?.write(to: URL(fileURLWithPath: path))
    }
}

struct KeybindingsPanel: View {
    @Bindable var store = KeybindingsStore.shared
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "keyboard").foregroundColor(Theme.claudeOrange)
                Text("Keybindings").font(.system(size: 13, weight: .bold, design: .monospaced))
                Text("~/.claude/keybindings.json").font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Spacer()
                Button("Save") { store.save() }
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.claudeOrange)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }.padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            ScrollView {
                VStack(spacing: 2) {
                    ForEach($store.bindings) { $b in
                        HStack {
                            NativeTextField(placeholder: "action", text: $b.action, monospaced: true)
                                .frame(width: 220, height: 22).padding(.horizontal, 4)
                                .background(Theme.surfaceBg)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                            NativeTextField(placeholder: "cmd+shift+k", text: $b.chord, monospaced: true)
                                .frame(height: 22).padding(.horizontal, 4)
                                .background(Theme.surfaceBg)
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                            Button {
                                store.bindings.removeAll { $0.id == b.id }
                            } label: {
                                Image(systemName: "minus.circle").foregroundColor(Theme.error)
                            }.buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 3)
                    }
                    Button {
                        store.bindings.append(.init(action: "custom", chord: "cmd+shift+?"))
                    } label: {
                        HStack { Image(systemName: "plus.circle"); Text("Add binding") }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.claudeOrange)
                    }.buttonStyle(.plain).padding(.top, 6)
                }.padding(.vertical, 6)
            }
        }
        .background(Theme.bg)
    }
}
