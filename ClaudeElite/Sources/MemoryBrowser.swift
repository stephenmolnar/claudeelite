import SwiftUI
import AppKit

@MainActor
@Observable final class MemoryStore {
    static let shared = MemoryStore()

    struct Entry: Identifiable, Hashable {
        var id: String { path }
        var path: String
        var filename: String
        var title: String
        var description: String
        var type: MemoryType
        var body: String
    }

    enum MemoryType: String, CaseIterable, Identifiable {
        case user, feedback, project, reference, unknown
        var id: String { rawValue }
        var color: Color {
            switch self {
            case .user: return Color(hex: "9C7DEB")
            case .feedback: return Theme.warning
            case .project: return Theme.info
            case .reference: return Theme.success
            case .unknown: return Theme.dimText
            }
        }
        var icon: String {
            switch self {
            case .user: return "person.crop.circle"
            case .feedback: return "bubble.left.and.exclamationmark.bubble.right"
            case .project: return "folder.fill.badge.gearshape"
            case .reference: return "link.circle"
            case .unknown: return "doc.text"
            }
        }
    }

    var entries: [Entry] = []
    var indexContents: String = ""
    private(set) var dir: String = ""

    init() {
        // Pull the path from the default memory_paths.auto that the current
        // session init message will report — or fall back to the standard one.
        let auto = DemoMode.claudeHome("projects/-Applications/memory")
        dir = auto
        refresh()
    }

    func refresh() {
        var out: [Entry] = []
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            for f in files.sorted() where f.hasSuffix(".md") && f != "MEMORY.md" {
                let p = "\(dir)/\(f)"
                guard let body = try? String(contentsOfFile: p) else { continue }
                out.append(parse(body: body, path: p, filename: f))
            }
        }
        entries = out
        indexContents = (try? String(contentsOfFile: "\(dir)/MEMORY.md")) ?? ""
    }

    private func parse(body: String, path: String, filename: String) -> Entry {
        var title = (filename as NSString).deletingPathExtension
        var description = ""
        var type = MemoryType.unknown
        var bodyText = body
        if body.hasPrefix("---") {
            let parts = body.components(separatedBy: "\n---\n")
            if parts.count >= 2 {
                let header = parts[0].replacingOccurrences(of: "---\n", with: "")
                for line in header.split(separator: "\n") {
                    let kv = line.split(separator: ":", maxSplits: 1)
                    if kv.count == 2 {
                        let k = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = kv[1].trimmingCharacters(in: .whitespaces)
                        if k == "name" { title = v }
                        if k == "description" { description = v }
                        if k == "type", let t = MemoryType(rawValue: v) { type = t }
                    }
                }
                bodyText = parts[1...].joined(separator: "\n---\n")
            }
        }
        return Entry(path: path, filename: filename, title: title,
                     description: description, type: type, body: bodyText)
    }

    func save(_ e: Entry) {
        var content = "---\n"
        content += "name: \(e.title)\n"
        if !e.description.isEmpty { content += "description: \(e.description)\n" }
        if e.type != .unknown { content += "type: \(e.type.rawValue)\n" }
        content += "---\n\n"
        content += e.body
        try? content.write(toFile: e.path, atomically: true, encoding: .utf8)
        refresh()
    }

    func delete(_ e: Entry) {
        try? FileManager.default.removeItem(atPath: e.path)
        refresh()
    }

    func createNew() -> Entry {
        let stamp = Int(Date().timeIntervalSince1970) % 100000
        let filename = "note_\(stamp).md"
        let path = "\(dir)/\(filename)"
        let e = Entry(path: path, filename: filename,
                      title: "note_\(stamp)",
                      description: "New memory — describe when to recall",
                      type: .project,
                      body: "Write the fact or rule here.\n\n**Why:** reason / context.\n**How to apply:** when this should kick in.")
        save(e)
        return e
    }
}

struct MemoryPanel: View {
    @Bindable var store = MemoryStore.shared
    @State private var selected: MemoryStore.Entry?
    @State private var filter: String = ""
    @State private var selectedType: MemoryStore.MemoryType? = nil

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "brain").foregroundColor(Theme.claudeOrange)
                    Text("Memory").font(.system(size: 12, weight: .bold, design: .monospaced))
                    Spacer()
                    Button { selected = store.createNew() } label: {
                        HStack(spacing: 3) { Image(systemName: "plus"); Text("New") }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Theme.claudeOrange.opacity(0.18))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                    Button { store.refresh() } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 11))
                    }.buttonStyle(.plain)
                }.padding(.horizontal, 8).padding(.vertical, 6)
                Divider().overlay(Theme.divider)

                HStack {
                    Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundColor(Theme.dimText)
                    NativeTextField(placeholder: "filter", text: $filter, monospaced: true).frame(height: 20)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.surfaceBg)

                // Type filter pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        pill(nil, "All")
                        ForEach(MemoryStore.MemoryType.allCases.filter { $0 != .unknown }) { t in
                            pill(t, t.rawValue)
                        }
                    }.padding(.horizontal, 6).padding(.vertical, 4)
                }

                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(filtered()) { e in
                            Button { selected = e } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: e.type.icon)
                                        .foregroundColor(e.type.color)
                                        .frame(width: 14)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(e.title)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundColor(selected?.id == e.id ? Theme.claudeOrange : Theme.text)
                                            .lineLimit(1)
                                        if !e.description.isEmpty {
                                            Text(e.description).font(.system(size: 9))
                                                .foregroundColor(Theme.dimText).lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(selected?.id == e.id ? Theme.claudeOrange.opacity(0.1) : Color.clear)
                                .overlay(alignment: .leading) {
                                    if selected?.id == e.id {
                                        Rectangle().fill(Theme.claudeOrange).frame(width: 2)
                                    }
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }

                Divider().overlay(Theme.divider)
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "\(store.dir)/MEMORY.md"))
                } label: {
                    HStack { Image(systemName: "list.bullet.rectangle"); Text("Open MEMORY.md index") }
                        .font(.system(size: 10))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
            }
            .frame(width: 280)
            .background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            if let e = selected ?? store.entries.first {
                MemoryEditor(entry: bindingFor(e))
            } else {
                Text("No memories. Click New to create one.")
                    .foregroundColor(Theme.dimText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bg)
        .onAppear { if selected == nil { selected = store.entries.first } }
    }

    @ViewBuilder private func pill(_ type: MemoryStore.MemoryType?, _ label: String) -> some View {
        Button {
            selectedType = (selectedType == type ? nil : type)
        } label: {
            HStack(spacing: 3) {
                if let t = type {
                    Image(systemName: t.icon).font(.system(size: 8))
                }
                Text(label).font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(selectedType == type ? (type?.color ?? Theme.claudeOrange).opacity(0.25) : Theme.cardBg)
            .foregroundColor(selectedType == type ? (type?.color ?? Theme.claudeOrange) : Theme.dimText)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain)
    }

    private func filtered() -> [MemoryStore.Entry] {
        let q = filter.lowercased()
        var all = store.entries
        if let t = selectedType { all = all.filter { $0.type == t } }
        if !q.isEmpty {
            all = all.filter {
                $0.title.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
                || $0.body.lowercased().contains(q)
            }
        }
        return all
    }

    private func bindingFor(_ e: MemoryStore.Entry) -> Binding<MemoryStore.Entry> {
        Binding(
            get: { store.entries.first(where: { $0.id == e.id }) ?? e },
            set: { new in
                if let i = store.entries.firstIndex(where: { $0.id == e.id }) {
                    store.entries[i] = new
                }
            }
        )
    }
}

struct MemoryEditor: View {
    @Binding var entry: MemoryStore.Entry
    @State private var dirty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: entry.type.icon).foregroundColor(entry.type.color).font(.system(size: 22))
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    Text(entry.filename).font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Menu {
                    ForEach(MemoryStore.MemoryType.allCases) { t in
                        Button(t.rawValue) { entry.type = t; dirty = true }
                    }
                } label: {
                    HStack {
                        Text(entry.type.rawValue).font(.system(size: 10, design: .monospaced))
                        Image(systemName: "chevron.down").font(.system(size: 8))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(entry.type.color.opacity(0.2))
                    .foregroundColor(entry.type.color)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .menuStyle(.borderlessButton).fixedSize()
                Button {
                    MemoryStore.shared.save(entry); dirty = false
                } label: {
                    Text("Save").padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Theme.claudeOrange)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain).disabled(!dirty)
                Button(role: .destructive) {
                    MemoryStore.shared.delete(entry)
                } label: {
                    Image(systemName: "trash").foregroundColor(Theme.error)
                }.buttonStyle(.plain)
            }
            Text("name").font(Font2.mono11).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "title", text: $entry.title, monospaced: true)
                .frame(height: 22).padding(.horizontal, 6)
                .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 4))
                .onChange(of: entry.title) { _, _ in dirty = true }
            Text("description (used to decide relevance)").font(Font2.mono11).foregroundColor(Theme.dimText)
            NativeTextField(placeholder: "when to recall this memory", text: $entry.description)
                .frame(height: 22).padding(.horizontal, 6)
                .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 4))
                .onChange(of: entry.description) { _, _ in dirty = true }
            Text("body").font(Font2.mono11).foregroundColor(Theme.dimText)
            MultilineComposer(text: $entry.body, placeholder: "the memory content", onSubmit: {})
                .frame(maxHeight: .infinity).background(Theme.surfaceBg)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                .onChange(of: entry.body) { _, _ in dirty = true }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
