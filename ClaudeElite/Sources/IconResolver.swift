import Foundation
import AppKit

/// Resolves a folder icon for a project path.
///
/// Previously this did a 6-deep breadth-first walk of the cwd looking for
/// xcassets / *.icns / Info.plist references. That walk called
/// `contentsOfDirectory(at:)` against arbitrary subpaths, which triggered
/// macOS TCC prompts every time the cwd was anywhere under
/// `~/Documents`, `~/Desktop`, `~/Downloads`, `/Volumes`, etc. — even with
/// Full Disk Access granted, the per-folder prompts still appeared.
///
/// The fix: never enumerate directories. `NSWorkspace.icon(forFile:)` queries
/// Launch Services for the system folder icon (or app icon if the path is an
/// .app bundle) and never trips TCC. Custom-icon detection is intentionally
/// dropped — the prompt loop was a far worse UX than a generic folder glyph.
enum IconResolver {
    struct Resolved {
        let data: Data
        let source: String
    }

    static func resolve(cwd: String) -> Resolved? {
        let path = (cwd as NSString).expandingTildeInPath
        // Use isReadableFile rather than fileExists; the latter can also
        // trigger TCC on some macOS versions when the path lives under a
        // protected root.
        guard FileManager.default.isReadableFile(atPath: path) else {
            return systemFallback()
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        guard let data = pngData(from: icon, size: 512) else {
            return systemFallback()
        }
        let source = path.hasSuffix(".app") ? "app_bundle" : "folder"
        return Resolved(data: data, source: source)
    }

    private static func systemFallback() -> Resolved? {
        let icon = NSWorkspace.shared.icon(forFile: "/")
        guard let data = pngData(from: icon, size: 512) else { return nil }
        return Resolved(data: data, source: "fallback")
    }

    private static func pngData(from image: NSImage, size: CGFloat) -> Data? {
        let targetSize = NSSize(width: size, height: size)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size), pixelsHigh: Int(size),
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0, bitsPerPixel: 32
        ) else { return nil }
        rep.size = targetSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: targetSize),
                   from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
