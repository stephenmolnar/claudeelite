import SwiftUI
import AppKit

/// Per-session message selection used for batch operations (e.g. attaching
/// many messages to a ticket at once).
@MainActor
@Observable final class MessageSelectionStore {
    static let shared = MessageSelectionStore()

    /// Selected event ids keyed by owning session id.
    private var selected: [UUID: Set<UUID>] = [:]
    /// Explicit "selection mode" flag per session, iMessage-style. When
    /// on, every message renders a tappable circle and taps toggle selection.
    private var modeActive: Set<UUID> = []
    /// Per-session anchor for shift-click range extension — the most recently
    /// toggled message, used as one endpoint of the range.
    private var anchor: [UUID: UUID] = [:]

    func selectedIds(in sessionId: UUID) -> Set<UUID> {
        selected[sessionId] ?? []
    }

    func isSelected(_ eventId: UUID, in sessionId: UUID) -> Bool {
        selected[sessionId]?.contains(eventId) ?? false
    }

    func isSelectionMode(in sessionId: UUID) -> Bool {
        modeActive.contains(sessionId)
    }

    /// Enter iMessage-style selection mode for the given session. If an event
    /// id is provided, that event is pre-selected.
    func enterMode(in sessionId: UUID, preselect: UUID? = nil) {
        modeActive.insert(sessionId)
        if let id = preselect {
            select(id, in: sessionId)
            anchor[sessionId] = id
        }
    }

    /// Exit selection mode and clear the selection.
    func exitMode(in sessionId: UUID) {
        modeActive.remove(sessionId)
        selected.removeValue(forKey: sessionId)
        anchor.removeValue(forKey: sessionId)
    }

    func toggle(_ eventId: UUID, in sessionId: UUID) {
        var s = selected[sessionId] ?? []
        if s.contains(eventId) { s.remove(eventId) } else { s.insert(eventId) }
        if s.isEmpty { selected.removeValue(forKey: sessionId) } else { selected[sessionId] = s }
        anchor[sessionId] = eventId
    }

    func select(_ eventId: UUID, in sessionId: UUID) {
        var s = selected[sessionId] ?? []
        s.insert(eventId)
        selected[sessionId] = s
    }

    func clear(in sessionId: UUID) {
        selected.removeValue(forKey: sessionId)
        anchor.removeValue(forKey: sessionId)
    }

    func count(in sessionId: UUID) -> Int { selected[sessionId]?.count ?? 0 }

    /// Shift-click: select every event between the anchor and `eventId`
    /// (inclusive), spanning every row kind — user/assistant text, thinking,
    /// tool use, tool result, etc. With no anchor yet, falls back to selecting
    /// just the tapped message and seeds it as the new anchor.
    func selectRange(to eventId: UUID, in sessionId: UUID) {
        let all = SessionStore.shared.loadEvents(for: sessionId)
        guard let target = all.firstIndex(where: { $0.id == eventId }) else { return }
        guard let anchorId = anchor[sessionId],
              let start = all.firstIndex(where: { $0.id == anchorId }) else {
            select(eventId, in: sessionId)
            anchor[sessionId] = eventId
            return
        }
        let lo = min(start, target), hi = max(start, target)
        var s = selected[sessionId] ?? []
        for i in lo...hi { s.insert(all[i].id) }
        selected[sessionId] = s
        anchor[sessionId] = eventId
    }

    /// Which kinds of rows to bulk-select.
    /// - sent: user messages.
    /// - received: everything Claude emits — assistant text, thinking,
    ///   tool use, tool result, system banners. Anything that isn't `sent`.
    /// - combined: every event row in the session.
    enum BulkKind { case sent, received, combined }

    /// Clears any existing selection, then selects every event matching `kind`.
    /// The ticket requires clear-then-select so toggling between Sent and
    /// Received gives the user the set they just asked for, not a union.
    func selectAll(_ kind: BulkKind, in sessionId: UUID) {
        let events = SessionStore.shared.loadEvents(for: sessionId)
        var s: Set<UUID> = []
        for e in events {
            let matches: Bool
            switch kind {
            case .sent:     matches = (e.kind == .userMessage)
            case .received: matches = (e.kind != .userMessage)
            case .combined: matches = true
            }
            if matches { s.insert(e.id) }
        }
        if s.isEmpty {
            selected.removeValue(forKey: sessionId)
        } else {
            selected[sessionId] = s
        }
    }
}

// MARK: - iMessage-style selection circle

struct MessageSelectionCircle: View {
    let isSelected: Bool
    let tint: Color
    var body: some View {
        ZStack {
            Circle()
                .stroke(Theme.dimText.opacity(0.55), lineWidth: 1.5)
                .frame(width: 22, height: 22)
            if isSelected {
                Circle()
                    .fill(tint)
                    .frame(width: 22, height: 22)
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isSelected)
        .contentShape(Rectangle())
    }
}

// MARK: - Attach sheet

/// Picker that takes a set of event ids (already-resolved roles / sessionId)
/// and attaches them to one or more selected tickets.
struct AttachToTicketSheet: View {
    let sessionId: UUID
    /// Events to attach — each tuple (eventId, role) so we don't have to
    /// re-resolve role from the DB.
    let events: [(id: UUID, role: String)]
    let onDismiss: () -> Void

    @Bindable var tickets = TicketStore.shared
    @Bindable var projects = ProjectStore.shared
    @State private var selectedTicketIds: Set<UUID> = []
    @State private var query: String = ""
    @State private var kindFilter: TicketStore.Kind? = nil
    @State private var showClosed = false
    @State private var filterProjectOnly = true
    @State private var showingCreate = false
    @State private var createKind: TicketStore.Kind = .bug

    private var sessionProjectId: UUID? {
        SessionStore.shared.sessions.first(where: { $0.id == sessionId })?.projectId
    }

    private var ticketPool: [TicketStore.Ticket] {
        var list = filterProjectOnly && sessionProjectId != nil
            ? tickets.tickets(in: sessionProjectId!)
            : tickets.tickets
        if !showClosed {
            list = list.filter { $0.status == .open || $0.status == .inProgress }
        }
        if let k = kindFilter { list = list.filter { $0.kind == k } }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.title.lowercased().contains(q)
                || $0.shortId.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
            }
        }
        return list
    }

    private var countLabel: String {
        events.count == 1 ? "1 message" : "\(events.count) messages"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 18))
                    .foregroundColor(Theme.claudeOrange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Attach \(countLabel) to ticket")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text(filterProjectOnly
                         ? "showing tickets for this project"
                         : "showing tickets across all projects")
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
                Button("New ticket…") {
                    showingCreate = true
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search tickets…", text: $query,
                                monospaced: true, fontSize: 13)
                    .frame(height: 22)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            HStack(spacing: 6) {
                Menu {
                    Button(action: { kindFilter = nil }) {
                        Label("All kinds", systemImage: "square.grid.2x2")
                    }
                    Divider()
                    ForEach(TicketStore.Kind.allCases, id: \.rawValue) { k in
                        Button(action: { kindFilter = k }) {
                            Label(k.label, systemImage: k.symbol)
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: kindFilter?.symbol ?? "line.3.horizontal.decrease")
                            .font(.system(size: 9))
                        Text(kindFilter?.label ?? "All kinds")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(kindFilter?.tint ?? Theme.dimText)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background((kindFilter?.tint ?? Theme.dimText).opacity(0.12))
                    .clipShape(Capsule())
                }
                .menuStyle(.borderlessButton).fixedSize()

                Toggle("This project only", isOn: $filterProjectOnly)
                    .font(.system(size: 10)).foregroundColor(Theme.dimText)
                    .toggleStyle(.checkbox)
                    .disabled(sessionProjectId == nil)

                Toggle("Include closed", isOn: $showClosed)
                    .font(.system(size: 10)).foregroundColor(Theme.dimText)
                    .toggleStyle(.checkbox)

                Spacer()
            }

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if ticketPool.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "tray")
                                .font(.system(size: 22))
                                .foregroundColor(Theme.dimText.opacity(0.4))
                            Text("no matching tickets")
                                .font(.system(size: 11)).foregroundColor(Theme.dimText)
                            Button("Create one") { showingCreate = true }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Theme.claudeOrange)
                        }
                        .frame(maxWidth: .infinity).padding(20)
                    } else {
                        ForEach(ticketPool) { t in
                            Button(action: {
                                if selectedTicketIds.contains(t.id) {
                                    selectedTicketIds.remove(t.id)
                                } else {
                                    selectedTicketIds.insert(t.id)
                                }
                            }) {
                                TicketPickerRow(ticket: t,
                                                isSelected: selectedTicketIds.contains(t.id))
                            }.buttonStyle(.plain)
                        }
                    }
                }.padding(.vertical, 2)
            }
            .frame(height: 300)

            HStack {
                if !selectedTicketIds.isEmpty {
                    Text("\(selectedTicketIds.count) ticket\(selectedTicketIds.count == 1 ? "" : "s") selected")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Button("Cancel", action: onDismiss)
                Button(selectedTicketIds.isEmpty
                       ? "Attach"
                       : "Attach to \(selectedTicketIds.count)") {
                    attach()
                }
                .keyboardShortcut(.return)
                .disabled(selectedTicketIds.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460)
        .background(Theme.panelBg)
        .sheet(isPresented: $showingCreate) {
            TicketCreateSheet(
                projectId: sessionProjectId,
                onCreate: { kind, title, desc, priority, _ in
                    guard let pid = sessionProjectId else { return }
                    let t = tickets.createTicket(projectId: pid, kind: kind,
                                                  title: title, description: desc,
                                                  priority: priority)
                    selectedTicketIds.insert(t.id)
                    showingCreate = false
                },
                onCancel: { showingCreate = false }
            )
        }
    }

    private func attach() {
        let ids = Array(selectedTicketIds)
        NSLog("[ce.AttachSheet] attach count=%d tickets=%d", events.count, ids.count)
        let pairs: [(id: UUID, role: String)] = events.map { ($0.id, $0.role) }
        tickets.attachEvents(pairs, sessionId: sessionId, ticketIds: ids)
        onDismiss()
    }
}

// MARK: - Floating selection toolbar (rendered at the top of chat when selection is non-empty)

struct MessageSelectionBar: View {
    let sessionId: UUID
    @Bindable var selection = MessageSelectionStore.shared
    @Bindable var tickets = TicketStore.shared
    @State private var showingAttach = false
    @State private var showingPickThread = false
    @State private var showingCreateTicket = false
    /// Local keyDown monitor — installed while selection mode is active so
    /// ⌘A fires even when focus is on the composer text view (which would
    /// otherwise consume the keystroke as its own "Select All").
    @State private var keyMonitor: Any? = nil

    private var isActive: Bool { selection.isSelectionMode(in: sessionId) }
    private var count: Int { selection.count(in: sessionId) }

    var body: some View {
        if isActive {
            HStack(spacing: 8) {
                Image(systemName: count == 0 ? "circle.dashed" : "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundColor(count == 0 ? Theme.dimText : Theme.claudeOrange)
                Text(count == 0
                     ? "Tap to select · ⇧-click for range · ⌘A for all"
                     : "\(count) message\(count == 1 ? "" : "s") selected")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()

                Menu {
                    Button("Select all combined") {
                        selection.selectAll(.combined, in: sessionId)
                    }
                    Button("Select all sent") {
                        selection.selectAll(.sent, in: sessionId)
                    }
                    Button("Select all received") {
                        selection.selectAll(.received, in: sessionId)
                    }
                    Divider()
                    Button("Clear selection") {
                        selection.clear(in: sessionId)
                    }
                    .disabled(count == 0)
                } label: {
                    HStack(spacing: 3) {
                        Text("Select all")
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7, weight: .bold))
                    }
                    .foregroundColor(Theme.dimText)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Menu {
                    Button("Copy messages") { copyMessages() }
                        .disabled(count == 0)
                    Divider()
                    Section("Attach as snippet to") {
                        Button("Current thread") { attachSnippetToCurrent() }
                            .disabled(count == 0)
                        Button("New thread (this project)") { attachSnippetToNewThread() }
                            .disabled(count == 0)
                        Button("Choose thread…") { showingPickThread = true }
                            .disabled(count == 0)
                    }
                    Divider()
                    Section("Send to guest agent") {
                        ForEach(recentGuestModels(), id: \.self) { guest in
                            Button(guest.displayName) {
                                sendSelectionToGuest(modelKey: GuestModelCatalog.key(for: guest))
                            }
                            .disabled(count == 0)
                        }
                        Button("Choose model…") {
                            sendSelectionToGuest(modelKey: nil)
                        }
                        .disabled(count == 0)
                    }
                    Divider()
                    Button("New ticket from selected…") { showingCreateTicket = true }
                        .disabled(count == 0)
                } label: {
                    HStack(spacing: 3) {
                        Text("Actions")
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7, weight: .bold))
                    }
                    .foregroundColor(count == 0 ? Theme.dimText : Theme.text)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(count == 0)

                Button(action: { showingAttach = true }) {
                    HStack(spacing: 4) {
                        Image(systemName: "ticket.fill").font(.system(size: 10))
                        Text(count <= 1
                             ? "Add to ticket…"
                             : "Add \(count) to ticket…")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(count == 0 ? Theme.dimText : .white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(count == 0 ? Theme.cardBg : Theme.claudeOrange)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(count == 0)

                Button(action: { selection.exitMode(in: sessionId) }) {
                    Text("Done")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.claudeOrange)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.claudeOrange.opacity(0.12))
                        .clipShape(Capsule())
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Theme.panelBg.opacity(0.95))
            .overlay(
                Rectangle().frame(height: 1)
                    .foregroundColor(Theme.claudeOrange.opacity(0.4)),
                alignment: .bottom
            )
            .sheet(isPresented: $showingAttach) {
                AttachToTicketSheet(
                    sessionId: sessionId,
                    events: resolvedEvents(),
                    onDismiss: {
                        showingAttach = false
                        selection.exitMode(in: sessionId)
                    }
                )
            }
            .sheet(isPresented: $showingPickThread) {
                PickSnippetTargetSheet(
                    sourceSessionId: sessionId,
                    snippetText: buildSelectedText(),
                    snippetTitle: sourceSessionTitle(),
                    onDismiss: {
                        showingPickThread = false
                        selection.exitMode(in: sessionId)
                    }
                )
            }
            .sheet(isPresented: $showingCreateTicket) {
                CreateTicketFromSelectionSheet(
                    sourceSessionId: sessionId,
                    selectedEvents: resolvedEvents(),
                    snippetText: buildSelectedText(),
                    onDismiss: {
                        showingCreateTicket = false
                        selection.exitMode(in: sessionId)
                    }
                )
            }
            .onAppear { installKeyMonitor() }
            .onDisappear { removeKeyMonitor() }
        }
    }

    private func sourceSessionTitle() -> String {
        SessionStore.shared.sessions.first(where: { $0.id == sessionId })?.title
            ?? "session"
    }

    private func sourceWorkingDir() -> String {
        SessionStore.shared.sessions.first(where: { $0.id == sessionId })?.workingDir
            ?? NSHomeDirectory()
    }

    private func buildSelectedText() -> String {
        MessageBulkText.format(
            sessionId: sessionId,
            selectedIds: selection.selectedIds(in: sessionId)
        )
    }

    private func makeSnippet() -> ComposerSnippet {
        ComposerSnippet(
            text: buildSelectedText(),
            sourceSessionId: sessionId,
            sourceSessionTitle: sourceSessionTitle(),
            sourceTimestamp: Date()
        )
    }

    private func copyMessages() {
        let text = buildSelectedText()
        guard !text.isEmpty else { return }
        let ids = Array(selection.selectedIds(in: sessionId)).map { $0.uuidString }
        let source: CopyAuditStore.Source = ids.count == 1 ? .single : .multiselect

        // Scrub before copying — replaces the pasteboard text with the
        // redacted version so secrets never leave the process unscrubbed.
        VaultValueCache.shared.ensureLoaded()
        let scrubbed = MessageScrubber.scrub(
            text, vaultValues: VaultValueCache.shared.values
        )

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(scrubbed.redactedText, forType: .string)

        CopyAuditStore.shared.recordCopy(
            source: source,
            sessionId: sessionId.uuidString,
            messageIds: ids,
            rawText: text,
            scrubbed: scrubbed,
            policy: "redact"
        )

        selection.exitMode(in: sessionId)
    }

    private func attachSnippetToCurrent() {
        let snip = makeSnippet()
        ComposerStore.shared.mutate(sessionId) { $0.snippets.append(snip) }
        NotificationCenter.default.post(
            name: .focusComposer, object: nil,
            userInfo: ["sessionId": sessionId]
        )
        selection.exitMode(in: sessionId)
    }

    private func recentGuestModels() -> [GuestModel] {
        GuestStore.shared.recentModelKeys
            .compactMap(GuestModelCatalog.model(forKey:))
    }

    private func sendSelectionToGuest(modelKey: String?) {
        let ids = Array(selection.selectedIds(in: sessionId))
        guard !ids.isEmpty else { return }
        let n = ids.count
        let label = "\(n) selected message\(n == 1 ? "" : "s") from \(sourceSessionTitle())"

        // Audit the share-thread path through the same scrubber so the
        // outbound text and its scrub result land in copy_audits.
        let text = buildSelectedText()
        VaultValueCache.shared.ensureLoaded()
        let scrubbed = MessageScrubber.scrub(
            text, vaultValues: VaultValueCache.shared.values
        )
        CopyAuditStore.shared.recordCopy(
            source: .shareThread,
            sessionId: sessionId.uuidString,
            messageIds: ids.map { $0.uuidString },
            rawText: text,
            scrubbed: scrubbed,
            policy: "redact"
        )

        var info: [AnyHashable: Any] = [
            "sessionId": sessionId,
            "eventIds": ids,
            "sourceLabel": label,
            "scrubbedText": scrubbed.redactedText,
        ]
        if let k = modelKey { info["modelKey"] = k }
        NotificationCenter.default.post(
            name: .sendToGuestAgent, object: nil, userInfo: info
        )
        selection.exitMode(in: sessionId)
    }

    private func attachSnippetToNewThread() {
        let snip = makeSnippet()
        let dir = sourceWorkingDir()
        let s = ClaudeSession(workingDir: dir)
        SessionStore.shared.liveSessions[s.id] = s
        SessionStore.shared.ensureSession(s)
        SessionStore.shared.loadSessions()
        ComposerStore.shared.mutate(s.id) { $0.snippets.append(snip) }
        NotificationCenter.default.post(
            name: .selectSession, object: nil,
            userInfo: ["sessionId": s.id]
        )
        selection.exitMode(in: sessionId)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        let sid = sessionId
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Only act while selection mode is still on for this session.
            guard MessageSelectionStore.shared.isSelectionMode(in: sid) else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
                MessageSelectionStore.shared.selectAll(.combined, in: sid)
                return nil  // consume so the composer doesn't also "select all" its text
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
    }

    /// Resolve each selected event id → role. We pull from SessionStore so
    /// this works even for historical events not currently in the live session.
    private func resolvedEvents() -> [(id: UUID, role: String)] {
        let events = SessionStore.shared.loadEvents(for: sessionId)
        let selected = selection.selectedIds(in: sessionId)
        return events.filter { selected.contains($0.id) }.map { evt in
            let role: String = (evt.kind == .userMessage) ? "user" : "assistant"
            return (evt.id, role)
        }
    }
}

// MARK: - Modifier used by EventRow

extension View {
    /// Adds selection affordance + context menu for ticket attachment.
    func messageTicketActions(event: ChatEvent, sessionId: UUID) -> some View {
        modifier(MessageTicketActionsModifier(event: event, sessionId: sessionId))
    }
}

struct MessageTicketActionsModifier: ViewModifier {
    let event: ChatEvent
    let sessionId: UUID

    @Bindable var selection = MessageSelectionStore.shared
    @Bindable var tickets = TicketStore.shared
    @State private var showingAttach = false

    private var role: String { event.kind == .userMessage ? "user" : "assistant" }
    private var isSelected: Bool { selection.isSelected(event.id, in: sessionId) }
    private var hasSelection: Bool { selection.count(in: sessionId) > 0 }
    private var selectionCount: Int { selection.count(in: sessionId) }

    func body(content: Content) -> some View {
        content
            .contextMenu { menuContent }
            .sheet(isPresented: $showingAttach) {
                AttachToTicketSheet(
                    sessionId: sessionId,
                    events: attachTargets(),
                    onDismiss: {
                        showingAttach = false
                        // Stay in selection mode so the user can keep selecting.
                    }
                )
            }
    }

    @ViewBuilder
    private var menuContent: some View {
        // Show linked tickets (if any).
        let linked = tickets.tickets(forEvent: event.id)
        if !linked.isEmpty {
            Section("Attached to") {
                ForEach(linked) { t in
                    Menu("\(t.shortId) — \(t.title)") {
                        Button("Open ticket") {
                            NotificationCenter.default.post(
                                name: .navigateTo, object: nil,
                                userInfo: ["pane": "tickets"]
                            )
                            NotificationCenter.default.post(
                                name: .selectTicket, object: nil,
                                userInfo: ["ticketId": t.id]
                            )
                        }
                        Button("Detach from ticket", role: .destructive) {
                            tickets.unlinkEvent(event.id, from: t.id)
                        }
                    }
                }
            }
            Divider()
        }

        // Attach actions — if already selecting, attach the whole selection.
        if hasSelection && selectionCount > 1 {
            Button("Add \(selectionCount) messages to ticket…") {
                showingAttach = true
            }
        } else {
            Button("Add message to ticket…") {
                selection.select(event.id, in: sessionId)
                showingAttach = true
            }
        }

        Divider()

        // Selection-mode entry / toggle.
        if selection.isSelectionMode(in: sessionId) {
            Button(isSelected ? "Deselect message" : "Select message") {
                selection.toggle(event.id, in: sessionId)
            }
            Button("Exit selection mode") {
                selection.exitMode(in: sessionId)
            }
        } else {
            Button("Select messages…") {
                selection.enterMode(in: sessionId, preselect: event.id)
            }
        }
    }

    private func attachTargets() -> [(id: UUID, role: String)] {
        let ids = selection.selectedIds(in: sessionId)
        let useSelection = !ids.isEmpty
        if useSelection {
            let events = SessionStore.shared.loadEvents(for: sessionId)
            return events.filter { ids.contains($0.id) }.map { e in
                let r = (e.kind == .userMessage) ? "user" : "assistant"
                return (e.id, r)
            }
        }
        return [(event.id, role)]
    }
}

extension Notification.Name {
    /// Payload: ["ticketId": UUID]
    static let selectTicket = Notification.Name("ClaudeElite.selectTicket")
}

// MARK: - Bulk-action helpers

/// Builds a single readable text block from a selection of events. Used by
/// "copy", "attach as snippet", and "new ticket from selected" so the three
/// flows produce identical text.
@MainActor
enum MessageBulkText {
    static func format(sessionId: UUID, selectedIds: Set<UUID>) -> String {
        guard !selectedIds.isEmpty else { return "" }
        let events = SessionStore.shared.loadEvents(for: sessionId)
        let chosen = events.filter { selectedIds.contains($0.id) }
        let f = DateFormatter()
        f.dateFormat = "MMM d · h:mma"
        let blocks = chosen.map { e -> String in
            let role = roleLabel(for: e)
            let stamp = f.string(from: e.timestamp).lowercased()
            let body = bodyText(for: e).trimmingCharacters(in: .whitespacesAndNewlines)
            return "[\(role) · \(stamp)]\n\(body)"
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func roleLabel(for e: ChatEvent) -> String {
        switch e.kind {
        case .userMessage:       return "user"
        case .assistantText:     return "assistant"
        case .assistantThinking: return "assistant (thinking)"
        case .guestText:         return "agent"
        case .toolUse:           return "tool: \(e.toolName ?? "?")"
        case .toolResult:        return "tool result"
        case .systemInit:        return "system"
        case .rateLimit:         return "rate-limit"
        case .turnResult:        return "turn"
        case .error:             return "error"
        }
    }

    private static func bodyText(for e: ChatEvent) -> String {
        switch e.kind {
        case .toolUse:
            if let inp = e.toolInput, !inp.isEmpty {
                return "\(e.text)\n\(inp)"
            }
            return e.text
        default:
            return e.text
        }
    }
}

// MARK: - Pick-thread sheet (attach selected messages as snippet to a thread)

/// Lets the user pick a destination thread for the snippet — across any project,
/// or start a brand-new thread inside a chosen project.
struct PickSnippetTargetSheet: View {
    let sourceSessionId: UUID
    let snippetText: String
    let snippetTitle: String
    let onDismiss: () -> Void

    @Bindable var projects = ProjectStore.shared
    @Bindable var sessions = SessionStore.shared
    @State private var query: String = ""
    @State private var selectedSessionId: UUID? = nil
    /// When non-nil, "Attach" creates a brand-new thread in this project
    /// instead of attaching to an existing one.
    @State private var newThreadProjectId: UUID? = nil

    private var sourceProjectId: UUID? {
        sessions.sessions.first(where: { $0.id == sourceSessionId })?.projectId
    }

    private var rows: [SessionStore.SessionRow] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var list = sessions.sessions
        if !q.isEmpty {
            list = list.filter {
                $0.title.lowercased().contains(q)
                || $0.workingDir.lowercased().contains(q)
            }
        }
        return list
    }

    private var rowsByProject: [(project: ProjectStore.Project?, rows: [SessionStore.SessionRow])] {
        var byPid: [UUID?: [SessionStore.SessionRow]] = [:]
        for r in rows { byPid[r.projectId, default: []].append(r) }
        var out: [(ProjectStore.Project?, [SessionStore.SessionRow])] = []
        // Source project first, then the rest in their existing order.
        if let pid = sourceProjectId, let p = projects.project(for: pid),
           let list = byPid[pid] {
            out.append((p, list))
            byPid.removeValue(forKey: pid)
        }
        for p in projects.projects {
            if let list = byPid[p.id] {
                out.append((p, list))
                byPid.removeValue(forKey: p.id)
            }
        }
        if let unassigned = byPid[nil] {
            out.append((nil, unassigned))
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "text.append")
                    .font(.system(size: 18))
                    .foregroundColor(Theme.claudeOrange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Attach \(messageCountLabel) as snippet")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.text)
                    Text("pick a thread to drop this snippet into")
                        .font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11)).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "search threads…", text: $query,
                                monospaced: true, fontSize: 13)
                    .frame(height: 22)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.surfaceBg)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))

            Divider().overlay(Theme.divider)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(rowsByProject, id: \.project?.id) { group in
                        if let p = group.project {
                            HStack(spacing: 6) {
                                ProjectIconBadge(project: p,
                                                 icon: projects.iconImage(for: p),
                                                 size: 14)
                                Text(p.name)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Theme.text)
                                Spacer()
                                Button("New thread here") {
                                    newThreadProjectId = p.id
                                    selectedSessionId = nil
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(
                                    newThreadProjectId == p.id ? Theme.claudeOrange : Theme.dimText
                                )
                            }
                            .padding(.top, 6).padding(.bottom, 2)
                        } else {
                            Text("Unassigned")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(Theme.dimText)
                                .padding(.top, 6).padding(.bottom, 2)
                        }
                        ForEach(group.rows) { row in
                            Button(action: {
                                selectedSessionId = row.id
                                newThreadProjectId = nil
                            }) {
                                threadRow(row)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 320)

            HStack {
                Spacer()
                Button("Cancel", action: onDismiss)
                Button(actionLabel) { performAttach() }
                    .keyboardShortcut(.return)
                    .disabled(selectedSessionId == nil && newThreadProjectId == nil)
            }
        }
        .padding(18)
        .frame(width: 460)
        .background(Theme.panelBg)
    }

    private var messageCountLabel: String {
        let n = MessageSelectionStore.shared.count(in: sourceSessionId)
        return n == 1 ? "1 message" : "\(n) messages"
    }

    private var actionLabel: String {
        if newThreadProjectId != nil { return "Start new thread + attach" }
        if selectedSessionId != nil { return "Attach" }
        return "Attach"
    }

    @ViewBuilder
    private func threadRow(_ row: SessionStore.SessionRow) -> some View {
        let isSelf = row.id == sourceSessionId
        let isPicked = selectedSessionId == row.id
        HStack(spacing: 8) {
            Image(systemName: isPicked ? "checkmark.circle.fill" : "bubble.left")
                .font(.system(size: 11))
                .foregroundColor(isPicked ? Theme.claudeOrange : Theme.dimText)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(row.title.isEmpty ? "(untitled)" : row.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if isSelf {
                        Text("current")
                            .font(.system(size: 8, weight: .bold))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Theme.claudeOrange.opacity(0.18))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(Capsule())
                    }
                }
                Text(row.workingDir)
                    .font(.system(size: 9))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text(relativeTime(row.updatedAt))
                .font(.system(size: 9)).foregroundColor(Theme.dimText)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(isPicked ? Theme.claudeOrange.opacity(0.10) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private func performAttach() {
        let title = SessionStore.shared.sessions
            .first(where: { $0.id == sourceSessionId })?.title ?? "session"
        let snip = ComposerSnippet(
            text: snippetText,
            sourceSessionId: sourceSessionId,
            sourceSessionTitle: title,
            sourceTimestamp: Date()
        )
        if let pid = newThreadProjectId {
            let dir = ProjectStore.shared.primaryDirectory(for: pid)?.path
                ?? NSHomeDirectory()
            let s = ClaudeSession(workingDir: dir)
            SessionStore.shared.liveSessions[s.id] = s
            SessionStore.shared.ensureSession(s)
            SessionStore.shared.loadSessions()
            ComposerStore.shared.mutate(s.id) { $0.snippets.append(snip) }
            NotificationCenter.default.post(
                name: .selectSession, object: nil,
                userInfo: ["sessionId": s.id]
            )
        } else if let sid = selectedSessionId {
            ComposerStore.shared.mutate(sid) { $0.snippets.append(snip) }
            NotificationCenter.default.post(
                name: .selectSession, object: nil,
                userInfo: ["sessionId": sid]
            )
        }
        onDismiss()
    }
}

// MARK: - Create-ticket-from-selection sheet

/// Wraps `TicketCreateSheet` with the selected messages prefilled as the
/// description, and on creation links every selected event to the new ticket
/// and (optionally) sends a start message in the source thread.
struct CreateTicketFromSelectionSheet: View {
    let sourceSessionId: UUID
    let selectedEvents: [(id: UUID, role: String)]
    let snippetText: String
    let onDismiss: () -> Void

    @Bindable var sessions = SessionStore.shared
    @Bindable var projects = ProjectStore.shared

    private var projectId: UUID? {
        sessions.sessions.first(where: { $0.id == sourceSessionId })?.projectId
            ?? projects.projectForCwd(
                sessions.sessions.first(where: { $0.id == sourceSessionId })?.workingDir ?? ""
            )?.id
    }

    var body: some View {
        TicketCreateSheet(
            projectId: projectId,
            sessionAvailable: true,
            initialKind: .task,
            initialTitle: "",
            initialDescription: prefilledDescription(),
            initialPriority: .med,
            onCreate: { kind, title, desc, priority, sendStart in
                guard let pid = projectId else { onDismiss(); return }
                let t = TicketStore.shared.createTicket(
                    projectId: pid, kind: kind, title: title,
                    description: desc, priority: priority
                )
                if !selectedEvents.isEmpty {
                    TicketStore.shared.attachEvents(
                        selectedEvents,
                        sessionId: sourceSessionId,
                        ticketIds: [t.id]
                    )
                }
                if sendStart {
                    TicketStore.shared.stick(t.id, to: sourceSessionId)
                    if let s = sessions.liveSessions[sourceSessionId] {
                        s.send("Please start working on this ticket.")
                    }
                }
                onDismiss()
            },
            onCancel: onDismiss
        )
    }

    private func prefilledDescription() -> String {
        guard !snippetText.isEmpty else { return "" }
        return "## Context\n\nSelected messages from this thread:\n\n"
            + snippetText
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n")
    }
}
