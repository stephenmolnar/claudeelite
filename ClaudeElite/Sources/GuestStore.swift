import Foundation
import SwiftUI

/// Per-invocation state for the "Get Agent" sheet. Lives in GuestStore so
/// the sheet UI can be a thin observer.
@Observable
@MainActor
final class GuestInvocation: Identifiable {
    enum Stage: Equatable {
        case picking            // user is choosing a model
        case joining            // animated "X is joining the thread…"
        case streaming          // request in flight (we don't actually stream
                                // bytes — providers return full text — but
                                // the UI shows a typing indicator)
        case ready              // draft returned, awaiting accept/edit/discard
        case failed(String)     // error message
    }

    /// Optional ad-hoc context. When non-nil, the invocation runs against
    /// just these messages (right-click "Send to guest agent" path) instead
    /// of the entire session transcript.
    struct OneShotContext {
        let messages: [GuestMessage]
        let sourceEventIds: [UUID]
        let sourceLabel: String
    }

    let id: UUID = UUID()
    let sessionId: UUID
    var stage: Stage = .picking
    var pickedModelKey: String?         // "<provider>:<modelId>"
    var draft: String = ""              // editable guest reply
    var startedAt: Date = Date()
    var finishedAt: Date?
    var oneShot: OneShotContext?

    init(sessionId: UUID, oneShot: OneShotContext? = nil) {
        self.sessionId = sessionId
        self.oneShot = oneShot
    }
}

/// App-wide store for "Get Agent" invocations. Tracks the currently-active
/// sheet per session, the recently-used providers, and persists the
/// resulting guest reply as a `ChatEvent` of kind `.guestText` so it shows
/// up in chat history, search, and ticket linking.
@Observable
@MainActor
final class GuestStore {
    static let shared = GuestStore()

    /// Currently-open invocation per session id.
    var active: [UUID: GuestInvocation] = [:]

    /// Most-recently-used model keys (front of list = most recent). Persisted
    /// to UserDefaults so the picker shows familiar choices first.
    var recentModelKeys: [String] = []

    private let recentsKey = "ClaudeElite.guestRecents.v1"
    private let maxRecents = 5

    init() {
        if let arr = UserDefaults.standard.array(forKey: recentsKey) as? [String] {
            recentModelKeys = arr
        }
    }

    // MARK: - Sheet lifecycle

    func open(for sessionId: UUID) -> GuestInvocation {
        let inv = GuestInvocation(sessionId: sessionId)
        active[sessionId] = inv
        return inv
    }

    /// Open an invocation pre-loaded with a one-shot context (right-click
    /// "Send to guest agent" / multi-select Actions). Caller can pass a
    /// preferred model key to skip the picker stage.
    func openOneShot(for sessionId: UUID,
                     context: GuestInvocation.OneShotContext,
                     preferredModelKey: String? = nil) -> GuestInvocation {
        let inv = GuestInvocation(sessionId: sessionId, oneShot: context)
        if let k = preferredModelKey { inv.pickedModelKey = k }
        active[sessionId] = inv
        return inv
    }

    func close(for sessionId: UUID) {
        active.removeValue(forKey: sessionId)
    }

    func current(for sessionId: UUID) -> GuestInvocation? { active[sessionId] }

    // MARK: - Recents

    func noteUse(_ key: String) {
        recentModelKeys.removeAll { $0 == key }
        recentModelKeys.insert(key, at: 0)
        if recentModelKeys.count > maxRecents {
            recentModelKeys = Array(recentModelKeys.prefix(maxRecents))
        }
        UserDefaults.standard.set(recentModelKeys, forKey: recentsKey)
    }

    // MARK: - Invocation

    /// Build the GuestMessage history for a session. We use only user +
    /// assistant text events (no tool noise, no system_init) so every
    /// provider gets a clean transcript.
    func buildHistory(for session: ClaudeSession) -> [GuestMessage] {
        var out: [GuestMessage] = []
        for e in session.events {
            switch e.kind {
            case .userMessage:
                if !e.text.isEmpty { out.append(.init(role: .user, text: e.text)) }
            case .assistantText:
                if !e.text.isEmpty { out.append(.init(role: .assistant, text: e.text)) }
            case .guestText:
                // Surface previous guest replies as assistant turns prefixed
                // with the model's identity so the new guest knows another
                // agent already weighed in.
                let label = GuestModelCatalog.model(forKey: e.model ?? "")?.displayName
                    ?? "Guest agent"
                if !e.text.isEmpty {
                    out.append(.init(role: .assistant, text: "[\(label)]\n\(e.text)"))
                }
            default: break
            }
        }
        return out
    }

    /// Build a GuestMessage list from a specific set of events (right-click
    /// "Send to guest agent" / multi-select Actions). Falls back to a single
    /// user-role wrapper when the selection contains nothing renderable.
    func buildOneShotMessages(sessionId: UUID, eventIds: [UUID]) -> [GuestMessage] {
        guard !eventIds.isEmpty else { return [] }
        let all = SessionStore.shared.loadEvents(for: sessionId)
        let idSet = Set(eventIds)
        let chosen = all.filter { idSet.contains($0.id) }
        var msgs: [GuestMessage] = []
        for e in chosen {
            switch e.kind {
            case .userMessage:
                if !e.text.isEmpty { msgs.append(.init(role: .user, text: e.text)) }
            case .assistantText, .assistantThinking:
                if !e.text.isEmpty { msgs.append(.init(role: .assistant, text: e.text)) }
            case .guestText:
                let label = GuestModelCatalog.model(forKey: e.model ?? "")?.displayName
                    ?? "Guest agent"
                if !e.text.isEmpty {
                    msgs.append(.init(role: .assistant, text: "[\(label)]\n\(e.text)"))
                }
            case .toolUse:
                let body = [e.text, e.toolInput ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                if !body.isEmpty {
                    msgs.append(.init(role: .assistant,
                        text: "[tool: \(e.toolName ?? "?")]\n\(body)"))
                }
            case .toolResult:
                if !e.text.isEmpty {
                    msgs.append(.init(role: .user, text: "[tool result]\n\(e.text)"))
                }
            default: break
            }
        }
        // Always end with a user turn so chat-completion APIs accept the
        // request. If the last forwarded message is already a user turn we
        // skip the nudge — otherwise we ask the guest to weigh in.
        if msgs.last?.role != .user {
            msgs.append(.init(role: .user, text: "What do you make of this?"))
        }
        return msgs
    }

    /// Build the system prompt — frames the guest as an outside reviewer
    /// joining the thread to draft the next user-facing reply.
    func systemPrompt(for guest: GuestModel, hostModel: String?) -> String {
        let hostLabel = hostModel ?? "Claude"
        return """
        You are \(guest.displayName), invited as a guest into a chat that has \
        been running between a user and a primary assistant (\(hostLabel)). \
        Read the full conversation history, then draft the *next* assistant \
        reply — what you would say if the user had asked you the same thing. \
        Be candid: agree, disagree, or extend the previous reply as you see \
        fit. Keep the same audience and tone the user expects in this thread. \
        Do not add a salutation or sign-off. Output only the reply body.
        """
    }

    /// System prompt for the right-click "send these specific messages"
    /// flow. The guest is asked to react to the forwarded snippet rather
    /// than continue an ongoing thread.
    func oneShotSystemPrompt(for guest: GuestModel,
                             hostModel: String?,
                             sourceLabel: String) -> String {
        let hostLabel = hostModel ?? "Claude"
        return """
        You are \(guest.displayName). The user is forwarding you \(sourceLabel) \
        from a chat between them and a primary assistant (\(hostLabel)) for a \
        second opinion. Read the forwarded content carefully, then respond \
        with your own take — agree, disagree, extend, or correct as you see \
        fit. Keep it focused on the forwarded content. Do not add a \
        salutation or sign-off. Output only the reply body.
        """
    }

    /// Run the guest invocation. Updates `inv.stage` as it progresses and
    /// places the resulting draft into `inv.draft`.
    func run(_ inv: GuestInvocation, in session: ClaudeSession) async {
        guard let key = inv.pickedModelKey,
              let guest = GuestModelCatalog.model(forKey: key) else {
            inv.stage = .failed("No model picked")
            return
        }
        guard let provider = GuestProviders.provider(for: guest.providerId) else {
            inv.stage = .failed("Unknown provider \(guest.providerId)")
            return
        }
        let needsKey = GuestProviderInfo.info(for: guest.providerId)?.requiresApiKey ?? true
        let apiKey = GuestProviders.apiKey(for: guest.providerId) ?? ""
        if needsKey && apiKey.isEmpty {
            inv.stage = .failed("Missing API key for \(guest.providerId.capitalized) — add it in Settings")
            return
        }
        let history: [GuestMessage]
        let system: String
        if let oneShot = inv.oneShot {
            history = oneShot.messages
            system = oneShotSystemPrompt(
                for: guest,
                hostModel: session.config.model,
                sourceLabel: oneShot.sourceLabel
            )
        } else {
            history = buildHistory(for: session)
            system = systemPrompt(for: guest, hostModel: session.config.model)
        }

        // Joining animation tick — visible for ~700ms even if the request is
        // instant, so the "agent walks in" beat doesn't get skipped.
        inv.stage = .joining
        try? await Task.sleep(nanoseconds: 700_000_000)
        inv.stage = .streaming

        do {
            let text = try await provider.generate(
                model: guest.id, system: system,
                history: history, apiKey: apiKey)
            inv.draft = text
            inv.finishedAt = Date()
            inv.stage = .ready
            noteUse(key)
        } catch {
            inv.stage = .failed(error.localizedDescription)
        }
    }

    /// Persist the guest's draft as a `.guestText` event in the session.
    /// Does NOT call `session.send()` — the guest reply is observational,
    /// not a new user turn. The user can separately copy/edit it into the
    /// composer if they want to forward it.
    @discardableResult
    func acceptDraft(_ inv: GuestInvocation, in session: ClaudeSession) -> ChatEvent? {
        guard !inv.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = inv.pickedModelKey,
              let guest = GuestModelCatalog.model(forKey: key) else { return nil }
        let body: String = {
            guard let one = inv.oneShot else { return inv.draft }
            return "[\(guest.displayName) · re: \(one.sourceLabel)]\n\n\(inv.draft)"
        }()
        let event = ChatEvent(
            sessionId: session.id,
            kind: .guestText,
            text: body,
            model: key,
            raw: nil
        )
        if SessionStore.shared.appendEvent(event) {
            session.events.append(event)
        }
        return event
    }

    /// Run a one-shot invocation directly from a payload (used by the
    /// right-click + multi-select entry points). The invocation is registered
    /// on `active` so the existing GetAgentSheet observer can render it.
    func startOneShot(sessionId: UUID,
                      eventIds: [UUID],
                      sourceLabel: String,
                      preferredModelKey: String? = nil,
                      additionalUserPrompt: String? = nil) -> GuestInvocation {
        var msgs = buildOneShotMessages(sessionId: sessionId, eventIds: eventIds)
        if let extra = additionalUserPrompt?
            .trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            // Replace the auto-nudge if it's there, otherwise append.
            if let last = msgs.last, last.role == .user,
               last.text == "What do you make of this?" {
                msgs.removeLast()
            }
            msgs.append(.init(role: .user, text: extra))
        }
        let ctx = GuestInvocation.OneShotContext(
            messages: msgs,
            sourceEventIds: eventIds,
            sourceLabel: sourceLabel
        )
        return openOneShot(for: sessionId, context: ctx,
                           preferredModelKey: preferredModelKey)
    }

    /// Send the guest's draft as a NEW user message (the "phone a friend"
    /// path the ticket spec calls out: take the guest's drafted reply and
    /// fire it back to Claude as if the user typed it). We tag it with a
    /// provenance preamble so Claude knows where the draft came from.
    func sendDraftAsUser(_ inv: GuestInvocation, in session: ClaudeSession) {
        guard !inv.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = inv.pickedModelKey,
              let guest = GuestModelCatalog.model(forKey: key) else { return }
        // First persist the guest reply itself so it stays in history even
        // after the user message is sent.
        _ = acceptDraft(inv, in: session)
        let banner = "[Guest agent · \(guest.displayName) drafted this reply]\n\n"
        session.send(banner + inv.draft)
    }
}

extension Notification.Name {
    /// Fired by the right-click "Send to guest agent" menu item and the
    /// multi-select Actions entry. userInfo:
    ///   sessionId: UUID         — required, target session
    ///   eventIds:  [UUID]       — required, source events to forward
    ///   sourceLabel: String     — required, "3 selected messages" / etc.
    ///   modelKey:  String?      — optional pre-pick (skip picker stage)
    ///   userPrompt: String?     — optional extra question for the guest
    static let sendToGuestAgent = Notification.Name("ClaudeElite.sendToGuestAgent")
}
