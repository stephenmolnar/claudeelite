import SwiftUI
import AppKit

// MARK: - Public entry — sheet wrapper

/// Modal sheet that drives one full Get Agent invocation cycle. Use:
///
///     .sheet(item: $invocation) { inv in
///         GetAgentSheet(invocation: inv, session: session)
///     }
struct GetAgentSheet: View {
    @Bindable var invocation: GuestInvocation
    @Bindable var session: ClaudeSession
    @Bindable private var store = GuestStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var search: String = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            stageBody
                .frame(minHeight: 320)
        }
        .frame(width: 560, height: 540)
        .background(Theme.bg)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.wave.2.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Get Agent")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(headerSubtitle)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
            Button {
                store.close(for: session.id)
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                    .padding(6)
                    .background(Theme.cardBg)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Close")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.panelBg)
    }

    private var headerSubtitle: String {
        switch invocation.stage {
        case .picking:  return "Invite another agent to read the thread and draft a reply"
        case .joining:  return "An agent is joining the thread…"
        case .streaming: return "Drafting their reply…"
        case .ready:    return "Draft ready — accept, edit, or discard"
        case .failed:   return "Something went wrong"
        }
    }

    // MARK: - Stage body

    @ViewBuilder
    private var stageBody: some View {
        switch invocation.stage {
        case .picking:
            ModelPickerStage(invocation: invocation, session: session,
                             search: $search)
        case .joining:
            JoiningStage(invocation: invocation)
        case .streaming:
            JoiningStage(invocation: invocation, drafting: true)
        case .ready:
            ReadyStage(invocation: invocation, session: session)
        case .failed(let msg):
            FailedStage(invocation: invocation, message: msg)
        }
    }
}

// MARK: - Stage 1 — model picker

private struct ModelPickerStage: View {
    @Bindable var invocation: GuestInvocation
    @Bindable var session: ClaudeSession
    @Binding var search: String
    @Bindable private var store = GuestStore.shared
    @Bindable private var ollama = OllamaDiscovery.shared

    private var filteredModels: [GuestModel] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return GuestModelCatalog.all }
        return GuestModelCatalog.all.filter {
            $0.displayName.lowercased().contains(q) ||
            $0.providerId.lowercased().contains(q) ||
            $0.tagline.lowercased().contains(q)
        }
    }

    private var recents: [GuestModel] {
        store.recentModelKeys.compactMap(GuestModelCatalog.model(forKey:))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Search
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                TextField("Search models — Claude, ChatGPT, Grok, Gemini, Ollama, …",
                          text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 14).padding(.top, 12)

            // Ollama daemon banner — green pulse when online, hint when not.
            OllamaPickerBanner()
                .padding(.horizontal, 14).padding(.top, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !recents.isEmpty && search.isEmpty {
                        sectionHeader("Recently used")
                        modelGrid(recents)
                    }

                    sectionHeader("All models")
                    modelGrid(filteredModels)
                }
                .padding(14)
            }
        }
        .onAppear { Task { await ollama.refresh() } }
    }

    private func sectionHeader(_ s: String) -> some View {
        Text(s.uppercased())
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .tracking(0.8)
            .foregroundColor(Theme.dimText)
    }

    private func modelGrid(_ models: [GuestModel]) -> some View {
        let cols = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: cols, spacing: 8) {
            ForEach(models) { m in
                ModelCard(model: m,
                          hasKey: ready(for: m),
                          onPick: { pick(m) })
            }
        }
    }

    /// "Ready" really means *invokable*: providers that don't need a key are
    /// ready iff their backend is reachable; everything else needs a Keychain key.
    private func ready(for m: GuestModel) -> Bool {
        let needsKey = GuestProviderInfo.info(for: m.providerId)?.requiresApiKey ?? true
        if !needsKey {
            if m.providerId == "ollama" {
                return OllamaDiscovery.shared.status == .online
            }
            if m.providerId == "grokbuild" {
                return GuestProviders.grokBuildAvailable()
            }
            return true
        }
        return GuestProviders.hasKey(for: m.providerId)
    }

    private func pick(_ m: GuestModel) {
        invocation.pickedModelKey = GuestModelCatalog.key(for: m)
        // Kick off the run on the main actor; UI advances through the
        // .joining / .streaming / .ready stages on its own.
        Task { @MainActor in
            await store.run(invocation, in: session)
        }
    }
}

/// Slim banner above the model grid that surfaces Ollama daemon state and
/// gives a one-click route into Settings to install it.
private struct OllamaPickerBanner: View {
    @Bindable private var disc = OllamaDiscovery.shared
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(color.opacity(0.25))
                    .frame(width: 18, height: 18)
                    .scaleEffect(pulse && online ? 1.6 : 1.0)
                    .opacity(pulse && online ? 0 : 0.7)
                    .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulse)
                Circle().fill(color).frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(headline)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(subline)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
            Button {
                Task { await disc.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                    .padding(6)
                    .background(Theme.surfaceBg)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Refresh local Ollama models")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(color.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .stroke(color.opacity(0.4), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .onAppear { pulse = true }
    }

    private var online: Bool { disc.status == .online }
    private var color: Color {
        switch disc.status {
        case .online: return Color(hex: "00B894")
        case .offline: return Theme.warning
        case .unknown: return Theme.dimText
        }
    }
    private var headline: String {
        switch disc.status {
        case .online: return "Ollama is online — \(disc.discoveredModels.count) local model\(disc.discoveredModels.count == 1 ? "" : "s") ready"
        case .offline: return "Ollama not running — local models disabled"
        case .unknown: return "Checking for local Ollama…"
        }
    }
    private var subline: String {
        switch disc.status {
        case .online: return "Local · unlimited · private — pick any \"(local)\" model below"
        case .offline(let why): return "settings → guests · \(why)"
        case .unknown: return ""
        }
    }
}

private struct ModelCard: View {
    let model: GuestModel
    let hasKey: Bool
    let onPick: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onPick) {
            HStack(alignment: .top, spacing: 10) {
                ModelBrandLogo(model: model, size: 16)
                    .frame(width: 28, height: 28)
                    .background(model.accent.opacity(0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    Text(model.tagline)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.dimText)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(hasKey ? Theme.success : Theme.warning)
                            .frame(width: 6, height: 6)
                        Text(hasKey ? "ready" : "needs API key")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundColor(hasKey ? Theme.success : Theme.warning)
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Theme.cardBg.opacity(0.95) : Theme.cardBg)
            .overlay(RoundedRectangle(cornerRadius: 9)
                .stroke(hovering ? model.accent.opacity(0.7) : Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(hasKey
              ? "Invite \(model.displayName) into the thread"
              : "\(model.displayName) — add the \(model.providerId.uppercased()) API key in Settings to enable")
    }
}

// MARK: - Stage 2/3 — joining / streaming animation

private struct JoiningStage: View {
    @Bindable var invocation: GuestInvocation
    var drafting: Bool = false

    @State private var bob = false

    private var model: GuestModel? {
        invocation.pickedModelKey.flatMap(GuestModelCatalog.model(forKey:))
    }

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            ZStack {
                // Pulse rings
                ForEach(0..<3) { i in
                    Circle()
                        .stroke(model?.accent ?? Theme.claudeOrange, lineWidth: 1.5)
                        .frame(width: 80, height: 80)
                        .scaleEffect(bob ? 1.6 + Double(i) * 0.25 : 0.9)
                        .opacity(bob ? 0 : 0.7)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)
                            .delay(Double(i) * 0.4), value: bob)
                }
                if let m = model {
                    ModelBrandLogo(model: m, size: 30)
                        .frame(width: 64, height: 64)
                        .background(m.accent.opacity(0.18))
                        .clipShape(Circle())
                        .scaleEffect(bob ? 1.05 : 1.0)
                        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                                   value: bob)
                }
            }
            VStack(spacing: 4) {
                Text(model?.displayName ?? "Guest agent")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Theme.text)
                Text(drafting
                     ? "is reading the thread and drafting a reply…"
                     : "is joining the thread…")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dimText)
                if drafting {
                    TypingDots(color: model?.accent ?? Theme.claudeOrange)
                        .padding(.top, 6)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .onAppear { bob = true }
    }
}

private struct TypingDots: View {
    let color: Color
    @State private var phase: Int = 0
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { i in
                Circle().fill(color)
                    .frame(width: 6, height: 6)
                    .opacity(phase == i ? 1 : 0.3)
            }
        }
        .onAppear {
            Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
                phase = (phase + 1) % 3
            }
        }
    }
}

// MARK: - Stage 4 — ready (draft preview + actions)

private struct ReadyStage: View {
    @Bindable var invocation: GuestInvocation
    @Bindable var session: ClaudeSession
    @Bindable private var store = GuestStore.shared
    @Environment(\.dismiss) private var dismiss

    private var model: GuestModel? {
        invocation.pickedModelKey.flatMap(GuestModelCatalog.model(forKey:))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Identity row — feels like a person joined the chat
            HStack(spacing: 10) {
                if let m = model {
                    ModelBrandLogo(model: m, size: 14)
                        .frame(width: 28, height: 28)
                        .background(m.accent.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 0) {
                        Text(m.displayName)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.text)
                        Text("joined this thread · \(m.providerId)")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dimText)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 12)

            // Draft body
            ScrollView {
                TextEditor(text: $invocation.draft)
                    .font(.system(size: 12))
                    .frame(minHeight: 220)
                    .padding(8)
                    .scrollContentBackground(.hidden)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .stroke(Theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .padding(.horizontal, 14).padding(.top, 10)

            // Action bar
            HStack(spacing: 8) {
                Button(role: .destructive) {
                    store.close(for: session.id)
                    dismiss()
                } label: {
                    Text("Discard")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundColor(Theme.dimText)
                        .background(Theme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(invocation.draft, forType: .string)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                        Text("Copy")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .foregroundColor(Theme.text)
                    .background(Theme.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help("Copy the guest's reply to the clipboard")

                Button {
                    _ = store.acceptDraft(invocation, in: session)
                    store.close(for: session.id)
                    dismiss()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "tray.and.arrow.down")
                        Text("Add to thread")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .foregroundColor(.white)
                    .background(model?.accent.opacity(0.85) ?? Theme.claudeOrange)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help("Drop the guest's reply into the chat history without sending it back to Claude")

                Button {
                    store.sendDraftAsUser(invocation, in: session)
                    store.close(for: session.id)
                    dismiss()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                        Text("Send to Claude")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .foregroundColor(.white)
                    .background(
                        LinearGradient(colors: [Theme.claudeOrange, Theme.claudeOrangeDeep],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help("Forward the guest's draft to Claude as the next user message")
            }
            .padding(14)
        }
    }
}

// MARK: - Stage 5 — failure

private struct FailedStage: View {
    @Bindable var invocation: GuestInvocation
    let message: String
    @Environment(\.dismiss) private var dismiss
    @Bindable private var store = GuestStore.shared

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundColor(Theme.warning)
            Text("The guest couldn't reply")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.text)
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(Theme.dimText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            HStack(spacing: 8) {
                Button("Try another model") {
                    invocation.pickedModelKey = nil
                    invocation.stage = .picking
                }
                .buttonStyle(.borderedProminent)
                Button("Close") {
                    store.close(for: invocation.sessionId)
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
