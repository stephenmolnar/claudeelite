import Foundation
import SwiftUI
import AppKit

/// Bridges ticket events into ambient UI reactions:
///  • LEDModeEngine: bumps `sessionActivity` so the LED border flickers
///    when a critical/incident ticket lands.
///  • NotificationCenter: posts `ticketCriticalEvent` so views (mascot,
///    overlays, future popovers) can play their own animations.
///  • Sound: optional system "tink" on critical creation (off by default).
@MainActor
enum TicketReactions {
    private static var subscribed = false
    private static var token: UUID?

    static func install() {
        guard !subscribed else { return }
        subscribed = true
        token = TicketEventBus.shared.subscribe { event in
            Task { @MainActor in handle(event) }
        }
    }

    private static func handle(_ event: TicketEventBus.Event) {
        // Drive LED on any new ticket; bump harder for critical/incident.
        let priority = event.priority ?? ""
        let kind = event.kind ?? ""
        switch event.type {
        case .ticketCreated:
            let bump: CGFloat = (priority == "critical" || kind == "incident") ? 1.0
                              : (priority == "high" ? 0.6 : 0.3)
            LEDModeEngine.shared.sessionActivity = max(
                LEDModeEngine.shared.sessionActivity, bump
            )
            if priority == "critical" || kind == "incident" {
                NotificationCenter.default.post(
                    name: .ticketCriticalEvent, object: nil,
                    userInfo: [
                        "shortId": event.shortId ?? "",
                        "title": event.title ?? "",
                        "kind": kind, "priority": priority
                    ]
                )
                NSSound(named: NSSound.Name("Tink"))?.play()
            }
        case .ticketUpdated:
            // Status flips to closed → small celebratory pulse.
            if event.changed?.contains("status") == true && event.status == "closed" {
                LEDModeEngine.shared.sessionActivity = max(
                    LEDModeEngine.shared.sessionActivity, 0.5
                )
            }
        default:
            break
        }
    }
}

extension Notification.Name {
    static let ticketCriticalEvent = Notification.Name("ce.ticketCriticalEvent")
}

/// Transient toast that pops in when a critical / incident ticket is opened.
/// Sits in ContentView's overlay alignment(.top), auto-dismisses after 6s.
struct CriticalTicketToast: View {
    let shortId: String
    let title: String
    let kind: String
    let priority: String
    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(Theme.error.opacity(0.2))
                    .frame(width: 36, height: 36)
                Image(systemName: kind == "incident" ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Theme.error)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(shortId).font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.error)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(priority.uppercased()).font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Theme.error)
                }
                Text(title).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.cardBg)
        .overlay(RoundedRectangle(cornerRadius: 12)
            .stroke(Theme.error.opacity(0.6), lineWidth: 1.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: Theme.error.opacity(0.3), radius: 12)
        .frame(maxWidth: 420)
    }
}
