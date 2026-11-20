import Foundation
import SwiftUI

// MARK: - Image-gen settings, composer controls, and inline result view.
// UI layer for the native in-process image framework (see MLXImageGen.swift).

@Observable
final class ImageGenSettings {
    static let shared = ImageGenSettings()

    var size: Int { didSet { d.set(size, forKey: "imageGen.size") } }
    var steps: Int { didSet { d.set(steps, forKey: "imageGen.steps") } }
    var seed: Int { didSet { d.set(seed, forKey: "imageGen.seed") } }
    var randomSeed: Bool { didSet { d.set(randomSeed, forKey: "imageGen.randomSeed") } }
    var cfg: Double { didSet { d.set(cfg, forKey: "imageGen.cfg") } }
    var negative: String { didSet { d.set(negative, forKey: "imageGen.negative") } }

    private let d = UserDefaults.standard
    private init() {
        size = d.object(forKey: "imageGen.size") as? Int ?? 0            // 0 => arch default
        steps = d.object(forKey: "imageGen.steps") as? Int ?? 0
        seed = d.object(forKey: "imageGen.seed") as? Int ?? 0
        randomSeed = d.object(forKey: "imageGen.randomSeed") as? Bool ?? true
        cfg = d.object(forKey: "imageGen.cfg") as? Double ?? 0
        negative = d.object(forKey: "imageGen.negative") as? String ?? ""
    }

    func resolvedSeed() -> Int {
        if randomSeed { let s = Int.random(in: 0...2_000_000_000); seed = s; return s }
        return seed
    }
}

/// Strips composer wire-format (leading @path attachments, [link] cards, quote
/// blocks, ticket banner) off a sent user message to recover the raw prompt.
enum ImagePromptCleaner {
    static func clean(_ raw: String) -> String {
        var kept: [String] = []
        var inTicketBanner = false
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[Ticket context]") { inTicketBanner = true; continue }
            if inTicketBanner {
                if t.isEmpty { inTicketBanner = false }
                else if t.hasPrefix("•") || line.hasPrefix("  ") { continue }
                else { inTicketBanner = false }
            }
            if line.hasPrefix("@/") || line.hasPrefix("[link]") { continue }
            if line.hasPrefix("> ") || line == ">" { continue }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Composer controls (visible only when an image model drives the thread)

struct ImageGenControlsBar: View {
    @Bindable var session: ClaudeSession
    @Bindable private var settings = ImageGenSettings.shared

    private var spec: ImageGenModelSpec? {
        guard let g = GuestModelCatalog.model(forKey: session.config.guestModelKey),
              g.providerId == "image" else { return nil }
        return ImageGenCatalog.spec(guestId: g.id)
    }

    private var effectiveSize: Int { settings.size == 0 ? (spec?.arch.defaultSize ?? 512) : settings.size }
    private var effectiveSteps: Int { settings.steps == 0 ? (spec?.arch.defaultSteps ?? 20) : settings.steps }

    var body: some View {
        if let spec {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Label(spec.displayName, systemImage: "photo.stack")
                        .font(.system(size: 10, weight: .bold)).foregroundColor(Theme.claudeOrange)

                    Picker("", selection: Binding(get: { effectiveSize },
                                                  set: { settings.size = $0 })) {
                        Text("512").tag(512); Text("768").tag(768); Text("1024").tag(1024)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 150)

                    HStack(spacing: 4) {
                        Text("Steps").font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                        Stepper(value: Binding(get: { effectiveSteps }, set: { settings.steps = $0 }), in: 1...50) {
                            Text("\(effectiveSteps)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .frame(minWidth: 18)
                        }.labelsHidden()
                    }

                    HStack(spacing: 4) {
                        Text("Seed").font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                        Button { settings.randomSeed.toggle() } label: {
                            Image(systemName: settings.randomSeed ? "dice.fill" : "number")
                                .foregroundColor(settings.randomSeed ? Theme.claudeOrange : Theme.dimText)
                        }.buttonStyle(.plain)
                        if !settings.randomSeed {
                            TextField("0", value: $settings.seed, format: .number)
                                .textFieldStyle(.roundedBorder).frame(width: 78)
                                .font(.system(size: 10, design: .monospaced))
                        }
                    }
                    Spacer()
                }
                if spec.arch.usesCFG {
                    HStack(spacing: 10) {
                        Text("CFG \(String(format: "%.1f", settings.cfg == 0 ? Double(spec.arch.defaultCFG) : settings.cfg))")
                            .font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText)
                            .frame(width: 54, alignment: .leading)
                        Slider(value: Binding(get: { settings.cfg == 0 ? Double(spec.arch.defaultCFG) : settings.cfg },
                                              set: { settings.cfg = $0 }), in: 1...10).frame(width: 120)
                        TextField("negative prompt (optional)", text: $settings.negative)
                            .textFieldStyle(.roundedBorder).font(.system(size: 10))
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surfaceBg.opacity(0.6))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.claudeOrange.opacity(0.25), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10).padding(.bottom, 4)
        }
    }
}

// MARK: - Inline generated-image view

struct GeneratedImageView: View {
    let path: String
    @State private var hovered = false

    var body: some View {
        Group {
            if let img = NSImage(contentsOfFile: path) {
                Image(nsImage: img)
                    .resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 460, maxHeight: 460)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.12), lineWidth: 1))
                    .shadow(color: .black.opacity(0.3), radius: 6, x: 0, y: 2)
                    .scaleEffect(hovered ? 1.01 : 1)
                    .animation(.easeInOut(duration: 0.12), value: hovered)
                    .onHover { hovered = $0 }
                    .onTapGesture { LightboxController.shared.show(paths: [path], startIndex: 0) }
            } else {
                RoundedRectangle(cornerRadius: 14).fill(Theme.surfaceBg)
                    .frame(width: 300, height: 200).overlay(ProgressView())
            }
        }
    }
}
