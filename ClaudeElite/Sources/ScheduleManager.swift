import SwiftUI
import AppKit

/// Cron-style recurring triggers the user can register via `/schedule`.
/// Persisted to a local JSON file so they survive relaunches.
@MainActor
@Observable final class ScheduleManager {
    static let shared = ScheduleManager()

    struct Trigger: Identifiable, Codable, Equatable {
        var id: UUID = UUID()
        var name: String
        var cron: String       // crontab syntax
        var prompt: String
        var workingDir: String
        var model: String
        var enabled: Bool
        var lastRun: Date?
        var nextRun: Date?
    }

    var triggers: [Trigger] = []
    private var tickTimer: Timer?

    private var storePath: String {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("schedule.json").path
    }

    init() {
        load()
        recomputeNextRuns()
        start()
    }

    func start() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func tick() {
        let now = Date()
        for i in triggers.indices where triggers[i].enabled {
            if let next = triggers[i].nextRun, next <= now {
                triggers[i].lastRun = now
                triggers[i].nextRun = CronCalc.next(from: now.addingTimeInterval(30), cron: triggers[i].cron)
                fire(triggers[i])
            }
        }
        save()
    }

    func recomputeNextRuns() {
        let now = Date()
        for i in triggers.indices {
            triggers[i].nextRun = CronCalc.next(from: now, cron: triggers[i].cron)
        }
    }

    private func fire(_ t: Trigger) {
        let session = ClaudeSession(workingDir: t.workingDir)
        session.config.model = t.model
        SessionStore.shared.liveSessions[session.id] = session
        SessionStore.shared.ensureSession(session)
        SessionStore.shared.loadSessions()
        session.send(t.prompt)
    }

    func add(_ t: Trigger) {
        var copy = t
        copy.nextRun = CronCalc.next(from: Date(), cron: copy.cron)
        triggers.append(copy); save()
    }

    func update(_ t: Trigger) {
        if let i = triggers.firstIndex(where: { $0.id == t.id }) {
            triggers[i] = t
            triggers[i].nextRun = CronCalc.next(from: Date(), cron: triggers[i].cron)
            save()
        }
    }

    func remove(_ id: UUID) {
        triggers.removeAll { $0.id == id }
        save()
    }

    func runNow(_ id: UUID) {
        guard let t = triggers.first(where: { $0.id == id }) else { return }
        fire(t)
    }

    private func load() {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: storePath)),
              let t = try? JSONDecoder().decode([Trigger].self, from: d) else { return }
        triggers = t
    }
    private func save() {
        let enc = JSONEncoder(); enc.outputFormatting = .prettyPrinted
        if let d = try? enc.encode(triggers) {
            try? d.write(to: URL(fileURLWithPath: storePath))
        }
    }
}

/// Tiny cron subset: "minute hour day-of-month month day-of-week".
/// Supports *, numeric values, and */N step expressions.
enum CronCalc {
    static func next(from start: Date, cron: String) -> Date? {
        let parts = cron.split(separator: " ").map(String.init)
        guard parts.count == 5 else { return nil }
        var d = Calendar(identifier: .gregorian)
        d.timeZone = .current
        var cal = Date(timeIntervalSince1970: floor(start.timeIntervalSince1970 / 60) * 60 + 60)
        // Search forward up to 2 years for match
        for _ in 0..<(60 * 24 * 366 * 2) {
            let comps = d.dateComponents([.minute, .hour, .day, .month, .weekday], from: cal)
            if match(parts[0], comps.minute ?? 0, range: 0...59),
               match(parts[1], comps.hour ?? 0, range: 0...23),
               match(parts[2], comps.day ?? 1, range: 1...31),
               match(parts[3], comps.month ?? 1, range: 1...12),
               match(parts[4], ((comps.weekday ?? 1) - 1), range: 0...6) {
                return cal
            }
            cal = d.date(byAdding: .minute, value: 1, to: cal) ?? cal
        }
        return nil
    }

    private static func match(_ spec: String, _ v: Int, range: ClosedRange<Int>) -> Bool {
        if spec == "*" { return true }
        if spec.hasPrefix("*/") {
            if let step = Int(spec.dropFirst(2)), step > 0 {
                return v % step == 0
            }
            return false
        }
        // comma-separated
        for part in spec.split(separator: ",") {
            if let n = Int(part), n == v { return true }
        }
        return false
    }
}

struct SchedulePanel: View {
    @Bindable var mgr = ScheduleManager.shared
    @State private var editing: ScheduleManager.Trigger?
    @State private var showingNew = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "clock.arrow.circlepath").foregroundColor(Theme.claudeOrange)
                Text("Schedule").font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                Button { editing = nil; showingNew = true } label: {
                    HStack(spacing: 3) { Image(systemName: "plus"); Text("New trigger") }
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.claudeOrange.opacity(0.2))
                        .foregroundColor(Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            if mgr.triggers.isEmpty {
                VStack(spacing: 6) {
                    Text("No scheduled triggers")
                        .foregroundColor(Theme.dimText).font(.system(size: 11, design: .monospaced))
                    Text("Click New trigger. Cron syntax: `*/5 * * * *` = every 5 minutes")
                        .foregroundColor(Theme.dimText.opacity(0.6)).font(.system(size: 10))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(mgr.triggers) { t in
                            TriggerRow(trigger: t,
                                       onEdit: { editing = t; showingNew = true },
                                       onRunNow: { mgr.runNow(t.id) },
                                       onToggle: {
                                var copy = t
                                copy.enabled.toggle()
                                mgr.update(copy)
                            },
                                       onDelete: { mgr.remove(t.id) })
                        }
                    }.padding(6)
                }
            }
        }
        .background(Theme.bg)
        .sheet(isPresented: $showingNew) {
            ScheduleEditor(initial: editing, isPresented: $showingNew)
        }
    }
}

struct TriggerRow: View {
    let trigger: ScheduleManager.Trigger
    let onEdit: () -> Void
    let onRunNow: () -> Void
    let onToggle: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle("", isOn: .constant(trigger.enabled))
                .toggleStyle(.switch).controlSize(.mini)
                .labelsHidden()
                .onTapGesture { onToggle() }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(trigger.name).font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    Text(trigger.cron).font(.system(size: 10, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Theme.cardBg).foregroundColor(Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    Text(trigger.model).font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Text(trigger.prompt)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
                HStack(spacing: 12) {
                    if let next = trigger.nextRun {
                        Label("next \(RelativeDateTimeFormatter().localizedString(for: next, relativeTo: Date()))",
                              systemImage: "forward.fill")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                    if let last = trigger.lastRun {
                        Label("ran \(RelativeDateTimeFormatter().localizedString(for: last, relativeTo: Date()))",
                              systemImage: "checkmark.circle")
                            .font(.system(size: 9))
                            .foregroundColor(Theme.dimText)
                    }
                }
            }
            Spacer()
            Button { onRunNow() } label: {
                Image(systemName: "play.circle.fill").foregroundColor(Theme.success)
            }.buttonStyle(.plain).help("Run now")
            Button { onEdit() } label: {
                Image(systemName: "pencil").foregroundColor(Theme.info)
            }.buttonStyle(.plain)
            Button { onDelete() } label: {
                Image(systemName: "trash").foregroundColor(Theme.error)
            }.buttonStyle(.plain)
        }
        .padding(10)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct ScheduleEditor: View {
    @State var initial: ScheduleManager.Trigger?
    @Binding var isPresented: Bool
    @State private var name: String = ""
    @State private var cron: String = "*/5 * * * *"
    @State private var prompt: String = ""
    @State private var workingDir: String = NSHomeDirectory()
    @State private var model: String = "opus"
    @State private var enabled: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(initial == nil ? "New trigger" : "Edit trigger")
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(Theme.claudeOrange)

            labeled("Name") {
                NativeTextField(placeholder: "deploy check", text: $name, monospaced: true)
                    .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            labeled("Cron (m h dom mon dow)") {
                HStack {
                    NativeTextField(placeholder: "*/5 * * * *", text: $cron, monospaced: true)
                        .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    // Presets
                    Menu {
                        Button("every 5 min") { cron = "*/5 * * * *" }
                        Button("every 15 min") { cron = "*/15 * * * *" }
                        Button("hourly") { cron = "0 * * * *" }
                        Button("daily 9am") { cron = "0 9 * * *" }
                        Button("weekdays 9am") { cron = "0 9 * * 1,2,3,4,5" }
                        Button("weekly Mon 10am") { cron = "0 10 * * 1" }
                    } label: { Text("Presets").font(.system(size: 10)) }
                    .menuStyle(.borderlessButton).fixedSize()
                }
            }
            labeled("Prompt") {
                MultilineComposer(text: $prompt, placeholder: "what Claude should do", onSubmit: {})
                    .frame(height: 90).background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
            }
            HStack(spacing: 10) {
                labeled("Working dir") {
                    HStack {
                        NativeTextField(placeholder: "/path", text: $workingDir, monospaced: true)
                            .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        Button {
                            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                            if p.runModal() == .OK, let u = p.url { workingDir = u.path }
                        } label: { Image(systemName: "folder") }
                    }
                }
                labeled("Model") {
                    Menu {
                        ForEach(ClaudeModel.all) { m in Button(m.displayName) { model = m.id } }
                    } label: {
                        Text(model).font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Theme.surfaceBg)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.menuStyle(.borderlessButton).fixedSize()
                }
            }
            Toggle("Enabled", isOn: $enabled).toggleStyle(.switch)

            HStack {
                if initial != nil {
                    Button("Delete", role: .destructive) {
                        if let t = initial { ScheduleManager.shared.remove(t.id) }
                        isPresented = false
                    }
                }
                Spacer()
                Button("Cancel") { isPresented = false }
                Button(initial == nil ? "Create" : "Save") {
                    var t = initial ?? ScheduleManager.Trigger(
                        name: name, cron: cron, prompt: prompt,
                        workingDir: workingDir, model: model, enabled: enabled)
                    t.name = name; t.cron = cron; t.prompt = prompt
                    t.workingDir = workingDir; t.model = model; t.enabled = enabled
                    if initial == nil { ScheduleManager.shared.add(t) }
                    else { ScheduleManager.shared.update(t) }
                    isPresented = false
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560)
        .background(Theme.bg)
        .onAppear {
            if let t = initial {
                name = t.name; cron = t.cron; prompt = t.prompt
                workingDir = t.workingDir; model = t.model; enabled = t.enabled
            }
        }
    }

    @ViewBuilder private func labeled<C: View>(_ l: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(l).font(Font2.mono11).foregroundColor(Theme.dimText)
            content()
        }
    }
}
