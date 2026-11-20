import SwiftUI

/// Brand-aware icon for each secret issuer. Looks for a bundled
/// Resources/issuer-<name>.{svg,png,jpg} and falls back to an SF Symbol.
/// SVG is preferred (macOS 13+ NSImage handles it natively).
struct IssuerIcon: View {
    let issuer: String
    var size: CGFloat = 20

    var body: some View {
        Group {
            if let nsImage = Self.loadBundled(issuer: issuer) {
                Image(nsImage: nsImage).resizable().scaledToFit()
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
    }

    private static func loadBundled(issuer: String) -> NSImage? {
        let exts = ["svg", "pdf", "png", "jpg", "jpeg"]
        // Main bundle first. Vault ships issuer-*.{svg,png} flat in
        // /Applications/Vault.app/Contents/Resources/, so Bundle.main
        // finds them without touching Bundle.module. `Bundle.module` in
        // an SPM app is the auto-generated resource accessor which
        // fatalErrors on failure — the deploy script places the resource
        // bundle at Contents/Resources/Vault_Vault.bundle instead of the
        // .app root that SPM's accessor searches (Apple forbids top-of-
        // .app files, so we can't move it). Reading Bundle.module before
        // finding a fallback would crash the app at first-icon render.
        for ext in exts {
            if let url = Bundle.main.url(forResource: "issuer-\(issuer)", withExtension: ext),
               let img = NSImage(contentsOf: url) {
                return img
            }
        }
        // Then the SPM resource bundle, using a safe Bundle(path:) lookup
        // that never triggers the auto-generated accessor's fatalError.
        if let sub = spmResourceBundle {
            for ext in exts {
                if let url = sub.url(forResource: "issuer-\(issuer)", withExtension: ext),
                   let img = NSImage(contentsOf: url) {
                    return img
                }
            }
        }
        // NSImage(named:) lookup as last resort.
        return NSImage(named: "issuer-\(issuer)")
    }

    // Best-effort lookup of the SPM-emitted Vault_Vault.bundle. Tried
    // in three places (main resources, main root, and the local .build
    // fallback) and returns nil if none are present — never fatals.
    private static let spmResourceBundle: Bundle? = {
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("Vault_Vault.bundle"),
            Bundle.main.bundleURL.appendingPathComponent("Vault_Vault.bundle"),
        ]
        for c in candidates {
            if let url = c, FileManager.default.fileExists(atPath: url.path),
               let b = Bundle(url: url) {
                return b
            }
        }
        return nil
    }()

    @ViewBuilder
    private var fallback: some View {
        switch issuer {
        case "github":        glyph("chevron.left.forwardslash.chevron.right", color: .white, bg: Color(white: 0.15))
        case "gmail":         glyph("envelope.fill", color: .white, bg: Color(red: 0.91, green: 0.30, blue: 0.27))
        case "etherscan":     glyph("link", color: .white, bg: Color(red: 0.16, green: 0.22, blue: 0.43))
        case "youtube":       glyph("play.rectangle.fill", color: .white, bg: Color(red: 1.00, green: 0.00, blue: 0.00))
        case "twitter":       glyph("bird.fill", color: .white, bg: Color(red: 0.11, green: 0.63, blue: 0.95))
        case "x":             glyph("xmark", color: .white, bg: .black)
        case "solana":        glyph("bolt.fill", color: .white, bg: Color(red: 0.61, green: 0.32, blue: 0.88))
        case "discord":       glyph("bubble.left.and.bubble.right.fill", color: .white, bg: Color(red: 0.345, green: 0.396, blue: 0.949))
        case "telegram":      glyph("paperplane.fill", color: .white, bg: Color(red: 0.149, green: 0.643, blue: 0.882))
        case "coinmarketcap": glyph("chart.bar.fill", color: .white, bg: Color(red: 0.106, green: 0.475, blue: 0.788))
        case "figma":         glyph("paintpalette.fill", color: .white, bg: Color(red: 0.949, green: 0.302, blue: 0.231))
        case "ahrefs":        glyph("magnifyingglass", color: .white, bg: Color(red: 0.114, green: 0.439, blue: 0.949))
        case "google":        glyph("g.circle.fill", color: .white, bg: Color(red: 0.259, green: 0.522, blue: 0.957))
        case "mongodb":       glyph("leaf.fill", color: .white, bg: Color(red: 0.082, green: 0.420, blue: 0.243))
        default:              glyph("key.fill", color: .white, bg: Theme.vaultGold)
        }
    }

    private func glyph(_ system: String, color: Color, bg: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(bg)
            Image(systemName: system)
                .font(.system(size: size * 0.55, weight: .bold))
                .foregroundColor(color)
        }
    }
}
