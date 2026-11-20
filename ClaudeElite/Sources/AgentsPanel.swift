import SwiftUI
import AppKit

/// Agent = ~/.claude/agents/<name>.md with YAML front-matter. This panel lists,
/// views, edits, and creates them. Reads the CLI's own inventory where possible.
@MainActor
@Observable final class AgentsManager {
    static let shared = AgentsManager()

    struct Agent: Identifiable, Hashable {
        var id: String { name }
        var name: String
        var description: String
        var tools: String
        var model: String?
        var path: String
        var body: String
    }

    var agents: [Agent] = []

    private let dir: String = {
        DemoMode.claudeHome("agents")
    }()

    init() { refresh() }

    func refresh() {
        let fm = FileManager.default
        var out: [Agent] = []
        if let files = try? fm.contentsOfDirectory(atPath: dir) {
            for f in files where f.hasSuffix(".md") {
                let path = "\(dir)/\(f)"
                if let contents = try? String(contentsOfFile: path) {
                    out.append(parse(contents, path: path,
                                     name: (f as NSString).deletingPathExtension))
                }
            }
        }
        agents = out.sorted { $0.name < $1.name }
    }

    private func parse(_ contents: String, path: String, name: String) -> Agent {
        var desc = "", tools = "", model: String? = nil, body = contents
        if contents.hasPrefix("---") {
            let parts = contents.components(separatedBy: "\n---\n")
            if parts.count >= 2 {
                let header = parts[0].replacingOccurrences(of: "---\n", with: "")
                for line in header.split(separator: "\n") {
                    let kv = line.split(separator: ":", maxSplits: 1)
                    if kv.count == 2 {
                        let k = kv[0].trimmingCharacters(in: .whitespaces)
                        let v = kv[1].trimmingCharacters(in: .whitespaces)
                        if k == "description" { desc = v }
                        if k == "tools" { tools = v }
                        if k == "model" { model = v }
                    }
                }
                body = parts[1...].joined(separator: "\n---\n")
            }
        }
        return Agent(name: name, description: desc, tools: tools, model: model,
                     path: path, body: body)
    }

    func save(_ a: Agent) {
        var content = "---\n"
        content += "name: \(a.name)\n"
        if !a.description.isEmpty { content += "description: \(a.description)\n" }
        if !a.tools.isEmpty { content += "tools: \(a.tools)\n" }
        if let m = a.model { content += "model: \(m)\n" }
        content += "---\n\n"
        content += a.body
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? content.write(toFile: a.path, atomically: true, encoding: .utf8)
        refresh()
    }

    func delete(_ a: Agent) {
        try? FileManager.default.removeItem(atPath: a.path)
        refresh()
    }

    func createNew() -> Agent {
        let name = "new-agent-\(Int(Date().timeIntervalSince1970) % 10000)"
        let a = Agent(name: name, description: "Describe when to use this agent",
                      tools: "*", model: nil,
                      path: "\(dir)/\(name).md",
                      body: "# \(name)\n\nYou are …\n")
        save(a)
        return a
    }
}

struct AgentsPanel: View {
    @Bindable var mgr = AgentsManager.shared
    @State private var selected: AgentsManager.Agent?
    @State private var filter = ""

    var body: some View {
        HStack(spacing: 0) {
            // List
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "person.2.fill").foregroundColor(Theme.claudeOrange)
                    Text("Agents").font(.system(size: 12, weight: .bold, design: .monospaced))
                    Spacer()
                    Button { selected = mgr.createNew() } label: {
                        HStack(spacing: 3) { Image(systemName: "plus"); Text("New") }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Theme.claudeOrange.opacity(0.18))
                            .foregroundColor(Theme.claudeOrange)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }.buttonStyle(.plain)
                    Button { mgr.refresh() } label: {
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

                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(filtered()) { a in
                            Button { selected = a } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(a.name).font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundColor(selected?.id == a.id ? Theme.claudeOrange : Theme.text)
                                    if !a.description.isEmpty {
                                        Text(a.description).font(.system(size: 9))
                                            .foregroundColor(Theme.dimText).lineLimit(2)
                                    }
                                    if !a.tools.isEmpty {
                                        Text("tools: \(a.tools)")
                                            .font(.system(size: 8, design: .monospaced))
                                            .foregroundColor(Theme.dimText.opacity(0.7))
                                            .lineLimit(1).truncationMode(.tail)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(selected?.id == a.id ? Theme.claudeOrange.opacity(0.10) : Color.clear)
                                .overlay(alignment: .leading) {
                                    if selected?.id == a.id {
                                        Rectangle().fill(Theme.claudeOrange).frame(width: 2)
                                    }
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(width: 260).background(Theme.panelBg)

            Divider().overlay(Theme.divider)

            // Editor
            if let a = selected ?? mgr.agents.first {
                AgentEditor(agent: bindingFor(a))
            } else {
                VStack {
                    Text("Select an agent or click New").foregroundColor(Theme.dimText)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bg)
        .onAppear { if selected == nil { selected = mgr.agents.first } }
    }

    private func filtered() -> [AgentsManager.Agent] {
        let q = filter.lowercased()
        if q.isEmpty { return mgr.agents }
        return mgr.agents.filter { $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q) }
    }

    private func bindingFor(_ a: AgentsManager.Agent) -> Binding<AgentsManager.Agent> {
        Binding(
            get: { mgr.agents.first(where: { $0.id == a.id }) ?? a },
            set: { new in
                if let i = mgr.agents.firstIndex(where: { $0.id == a.id }) {
                    mgr.agents[i] = new
                }
            }
        )
    }
}

struct AgentEditor: View {
    @Binding var agent: AgentsManager.Agent
    @State private var dirty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "person.crop.circle.fill").foregroundColor(Theme.claudeOrange).font(.system(size: 22))
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.name)
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.text)
                    Text(DemoMode.displayPath(agent.path))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                }
                Spacer()
                Button {
                    AgentsManager.shared.save(agent); dirty = false
                } label: {
                    Text("Save").padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Theme.claudeOrange)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain).disabled(!dirty)
                Button(role: .destructive) {
                    AgentsManager.shared.delete(agent)
                } label: {
                    Image(systemName: "trash").foregroundColor(Theme.error)
                }.buttonStyle(.plain)
            }

            labeledRow("description") {
                NativeTextField(placeholder: "when to use", text: $agent.description)
                    .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .onChange(of: agent.description) { _, _ in dirty = true }
            }
            labeledRow("tools") {
                NativeTextField(placeholder: "* or Read, Write, …", text: $agent.tools, monospaced: true)
                    .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .onChange(of: agent.tools) { _, _ in dirty = true }
            }
            labeledRow("model (optional)") {
                NativeTextField(placeholder: "opus / sonnet / haiku", text: Binding(
                    get: { agent.model ?? "" },
                    set: { agent.model = $0.isEmpty ? nil : $0 }
                ), monospaced: true)
                .frame(height: 22).padding(.horizontal, 6).background(Theme.surfaceBg)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .onChange(of: agent.model) { _, _ in dirty = true }
            }
            labeledRow("prompt body") {
                MultilineComposer(text: $agent.body,
                                  placeholder: "instructions + system prompt",
                                  onSubmit: {})
                    .frame(maxHeight: .infinity)
                    .background(Theme.surfaceBg)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.border, lineWidth: 1))
                    .onChange(of: agent.body) { _, _ in dirty = true }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func labeledRow<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Font2.mono11).foregroundColor(Theme.dimText)
            content()
        }
    }
}
