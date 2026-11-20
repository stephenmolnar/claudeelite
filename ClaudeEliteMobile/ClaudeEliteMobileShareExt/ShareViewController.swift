import UIKit
import UniformTypeIdentifiers
import ObjectiveC

/// Minimal share-sheet target. It doesn't do the project/thread picking itself —
/// it captures the shared text (selected text, a URL, or a forwarded email body),
/// stashes it in the shared App Group container, opens the host ClaudeElite app,
/// and returns. The host app then shows the "new session or existing thread"
/// intake pre-filled with this text.
final class ShareViewController: UIViewController {
    static let appGroup = "group.com.stephen.claudeelitemobile"
    static let pendingTextKey = "pendingShareText"
    static let pendingAtKey = "pendingShareAt"

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await self.handleShare() }
    }

    private func handleShare() async {
        let text = await extractSharedText()
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let defaults = UserDefaults(suiteName: Self.appGroup)
            defaults?.set(text, forKey: Self.pendingTextKey)
            defaults?.set(Date().timeIntervalSince1970, forKey: Self.pendingAtKey)
            openHostApp()
        }
        extensionContext?.completeRequest(returningItems: nil)
    }

    /// Pull the best available text out of every attachment across all input
    /// items: plain text wins, then a URL (page/email link), then any string.
    private func extractSharedText() async -> String? {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else { return nil }
        var url: String?
        for item in items {
            // A subject/content string on the item itself (e.g. mail forwards).
            if let attributed = item.attributedContentText?.string,
               !attributed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return attributed
            }
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let s = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                    return s
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.text.identifier),
                   let s = try? await provider.loadItem(forTypeIdentifier: UTType.text.identifier) as? String {
                    return s
                }
                if url == nil, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let u = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
                    url = u.absoluteString
                }
            }
        }
        return url
    }

    /// Open the host app via its custom URL scheme using the responder-chain
    /// `openURL:` hack (UIApplication.shared is unavailable inside extensions).
    private func openHostApp() {
        guard let url = URL(string: "claudeelite://share") else { return }
        let selector = sel_registerName("openURL:")
        var responder: UIResponder? = self
        while let r = responder {
            if r.responds(to: selector) {
                _ = r.perform(selector, with: url)
                return
            }
            responder = r.next
        }
    }
}
