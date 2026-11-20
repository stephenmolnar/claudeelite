import UserNotifications
import UniformTypeIdentifiers

/// UNNotificationServiceExtension that downloads `imageUrl` from the push
/// payload (the Mac's LAN endpoint serving the current project's Finder icon)
/// and attaches it, so the banner shows the icon of the project the session is
/// working inside of. Any failure (off-LAN, no icon) falls through to the
/// system default, which shows the app icon.
final class NotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        let attempt = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        self.bestAttempt = attempt

        guard
            let raw = request.content.userInfo["imageUrl"] as? String,
            !raw.isEmpty,
            let url = URL(string: raw)
        else {
            contentHandler(attempt)
            return
        }

        let task = URLSession.shared.downloadTask(with: url) { localURL, _, _ in
            defer { contentHandler(attempt) }
            guard let localURL else { return }

            let dest = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(UUID().uuidString + ".png")
            try? FileManager.default.moveItem(at: localURL, to: dest)

            let options = [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier]
            if let attachment = try? UNNotificationAttachment(identifier: "projectIcon",
                                                              url: dest,
                                                              options: options) {
                attempt.attachments = [attachment]
            }
        }
        task.resume()
    }

    override func serviceExtensionTimeWillExpire() {
        if let handler = contentHandler, let attempt = bestAttempt {
            handler(attempt)
        }
    }
}
