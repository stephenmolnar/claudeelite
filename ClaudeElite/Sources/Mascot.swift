import SwiftUI
import AppKit

/// Clawd — pixel-art mascot loaded from the bundle's Resources/claude_mascot.png.
/// Rendered with pixel-perfect nearest-neighbor scaling so the chunky pixels stay crisp.
struct Mascot: View {
    var size: CGFloat = 96
    var animated: Bool = true
    var tint: Color? = nil
    @State private var bob: CGFloat = 0
    @State private var blinkEyes: Bool = false

    var body: some View {
        ZStack {
            if let img = MascotBundle.nsImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.none)            // keep the pixels crunchy
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .opacity(blinkEyes ? 0.75 : 1.0)
                    .offset(y: bob)
            } else {
                // Fallback — draw a simple pixel block so the layout never breaks.
                RoundedRectangle(cornerRadius: 4)
                    .fill(Theme.claudeOrange)
                    .frame(width: size, height: size)
                    .overlay(Text("?").font(.system(size: size * 0.4, weight: .bold)))
            }
        }
        .onAppear { if animated { startBob(); startBlink() } }
    }

    private func startBob() {
        withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
            bob = -6
        }
    }

    private func startBlink() {
        Timer.scheduledTimer(withTimeInterval: 3.5, repeats: true) { _ in
            withAnimation(.easeInOut(duration: 0.12)) { blinkEyes = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.easeInOut(duration: 0.12)) { blinkEyes = false }
            }
        }
    }
}

/// Resolves the mascot PNG. In the deployed .app we copy claude_mascot.png
/// directly into Contents/Resources/, so Bundle.main finds it. SPM resource
/// bundles are also searched as a fallback for `swift run` development builds.
enum MascotBundle {
    static let nsImage: NSImage? = {
        if let img = NSImage(named: "claude_mascot") { return img }
        if let url = Bundle.main.url(forResource: "claude_mascot", withExtension: "png"),
           let img = NSImage(contentsOf: url) { return img }
        // SPM auxiliary bundles live next to the executable as *.bundle dirs.
        if let execURL = Bundle.main.executableURL {
            let parent = execURL.deletingLastPathComponent()
            let fm = FileManager.default
            if let items = try? fm.contentsOfDirectory(atPath: parent.path) {
                for item in items where item.hasSuffix(".bundle") {
                    let candidate = parent.appendingPathComponent(item)
                        .appendingPathComponent("claude_mascot.png")
                    if fm.fileExists(atPath: candidate.path),
                       let img = NSImage(contentsOf: candidate) { return img }
                }
            }
        }
        return nil
    }()
}
