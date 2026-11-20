import SwiftUI
import AppKit

/// Visual builder for the Claude CLI statusline template.
/// Writes to ~/.claude/settings.json's `statusLine.type` + `statusLine.command`.
struct StatuslineEditor: View {
    @State private var template: String = "{model} {cwd} {branch} {cost}"
    @State private var command: String = ""
    @State private var useCommand: Bool = false
    @State private var currentBranch: String = ""
    @State private var cwd: String = NSHomeDirectory()
    @State private var cost: Double = 0.0123

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "dock.rectangle").foregroundColor(Theme.claudeOrange)
                Text("Statusline").font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .padding(.horizontal, 10).padding(.vertical, 4)
            }

            Toggle("Use external command instead of template", isOn: $useCommand)
                .toggleStyle(.switch)

            if useCommand {
                Text("Shell command (exit code 0, stdout = statusline)")
                    .font(Font2.mono11).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "~/.claude/scripts/statusline.sh",
                                text: $command, monospaced: true)
                    .frame(height: 24).padding(.horizontal, 6).background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                Text("Template").font(Font2.mono11).foregroundColor(Theme.dimText)
                NativeTextField(placeholder: "{model} {cwd}", text: $template, monospaced: true, fontSize: 13)
                    .frame(height: 28).padding(.horizontal, 8).background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                // Variable buttons
                Text("Tap to insert").font(.system(size: 9)).foregroundColor(Theme.dimText)
                FlowLayout(spacing: 4) {
                    ForEach(variables, id: \.0) { v in
                        Button {
                            template.append(v.0)
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(v.0).font(Font2.mono11).foregroundColor(Theme.claudeOrange)
                                Text(v.1).font(.system(size: 9)).foregroundColor(Theme.dimText)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Theme.cardBg)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                        }.buttonStyle(.plain)
                    }
                }
            }

            Text("Preview").font(Font2.mono11).foregroundColor(Theme.dimText)
            HStack {
                Image(systemName: "sparkles").foregroundColor(Theme.claudeOrange)
                Text(renderedPreview())
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(Theme.text)
                Spacer()
            }
            .padding(8)
            .background(Theme.surfaceBg)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            Spacer()
        }
        .padding(14)
        .background(Theme.bg)
        .onAppear { load(); detectBranch() }
    }

    private let variables: [(String, String)] = [
        ("{model}", "current model"),
        ("{cwd}", "working dir"),
        ("{branch}", "git branch"),
        ("{cost}", "session cost"),
        ("{tokens}", "total tokens"),
        ("{session}", "session id"),
        ("{effort}", "effort level"),
        ("{status}", "rate limit status"),
    ]

    private func renderedPreview() -> String {
        template
            .replacingOccurrences(of: "{model}", with: "opus")
            .replacingOccurrences(of: "{cwd}", with: (cwd as NSString).lastPathComponent)
            .replacingOccurrences(of: "{branch}", with: currentBranch.isEmpty ? "main" : currentBranch)
            .replacingOccurrences(of: "{cost}", with: String(format: "$%.3f", cost))
            .replacingOccurrences(of: "{tokens}", with: "12.5K")
            .replacingOccurrences(of: "{session}", with: "fe52c4")
            .replacingOccurrences(of: "{effort}", with: "medium")
            .replacingOccurrences(of: "{status}", with: "allowed")
    }

    private func detectBranch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["rev-parse", "--abbrev-ref", "HEAD"]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
        currentBranch = String(data: out.fileHandleForReading.readDataToEndOfFile(),
                               encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func load() {
        let path = DemoMode.claudeHome("settings.json")
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let sl = o["statusLine"] as? [String: Any] else { return }
        if let t = sl["template"] as? String { template = t }
        if let c = sl["command"] as? String, !c.isEmpty { command = c; useCommand = true }
    }

    private func save() {
        let path = DemoMode.claudeHome("settings.json")
        var top: [String: Any] = [:]
        if let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            top = o
        }
        var sl: [String: Any] = top["statusLine"] as? [String: Any] ?? [:]
        if useCommand {
            sl["type"] = "command"
            sl["command"] = command
            sl.removeValue(forKey: "template")
        } else {
            sl["type"] = "template"
            sl["template"] = template
            sl.removeValue(forKey: "command")
        }
        top["statusLine"] = sl
        if let d = try? JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted]) {
            try? d.write(to: URL(fileURLWithPath: path))
        }
    }
}
