import SwiftUI

@MainActor
@Observable final class DoctorRunner {
    static let shared = DoctorRunner()
    var output: String = ""
    var isRunning = false
    var version: String = ""

    func run() async {
        isRunning = true
        output = await ClaudeCLI.doctor()
        version = await ClaudeCLI.version()
        isRunning = false
    }
}

struct DoctorPanel: View {
    @Bindable var runner = DoctorRunner.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "stethoscope").foregroundColor(Theme.claudeOrange)
                Text("Doctor").font(.system(size: 13, weight: .bold, design: .monospaced))
                if !runner.version.isEmpty {
                    Text(runner.version).font(.system(size: 10, design: .monospaced))
                        .foregroundColor(Theme.dimText)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Spacer()
                if runner.isRunning { ProgressView().controlSize(.small).scaleEffect(0.7) }
                Button { Task { await runner.run() } } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "play.circle")
                        Text("Run doctor")
                    }.font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.claudeOrange.opacity(0.2))
                        .foregroundColor(Theme.claudeOrange)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    DiagRow(label: "Claude CLI binary", value: ClaudeBinary.path, status: .ok)
                    DiagRow(label: "CLI version", value: runner.version.isEmpty ? "—" : runner.version,
                            status: runner.version.isEmpty ? .unknown : .ok)
                    DiagRow(label: "User config dir",
                            value: DemoMode.claudeHome,
                            status: FileManager.default.fileExists(atPath: DemoMode.claudeHome) ? .ok : .error)
                    DiagRow(label: "settings.json",
                            value: DemoMode.claudeHome("settings.json"),
                            status: FileManager.default.fileExists(atPath: DemoMode.claudeHome("settings.json")) ? .ok : .unknown)
                    DiagRow(label: "Memory dir",
                            value: MemoryStore.shared.dir,
                            status: FileManager.default.fileExists(atPath: MemoryStore.shared.dir) ? .ok : .unknown)
                    DiagRow(label: "Elite DB",
                            value: "\(NSHomeDirectory())/Library/Application Support/ClaudeElite/sessions.sqlite",
                            status: .ok)

                    HStack {
                        Image(systemName: PermissionsHelper.hasFullDiskAccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(PermissionsHelper.hasFullDiskAccess ? Theme.success : Theme.error)
                        Text("Full Disk Access").font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.text).frame(width: 180, alignment: .leading)
                        Text(PermissionsHelper.hasFullDiskAccess
                             ? "granted — no more permission prompts"
                             : "missing — every Documents/Desktop/Photos access will prompt")
                            .font(Font2.mono11)
                            .foregroundColor(PermissionsHelper.hasFullDiskAccess ? Theme.dimText : Theme.error)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if !PermissionsHelper.hasFullDiskAccess {
                            Button {
                                PermissionsHelper.presentFDAAlert(force: true)
                            } label: {
                                Text("Fix")
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Theme.claudeOrange.opacity(0.2))
                                    .foregroundColor(Theme.claudeOrange)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                    .background(Theme.panelBg)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                    if !runner.output.isEmpty {
                        Text("Raw output").font(Font2.mono11).foregroundColor(Theme.claudeOrange).padding(.top, 10)
                        Text(runner.output)
                            .font(Font2.mono11).foregroundColor(Theme.text).textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surfaceBg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }.padding(14)
            }
        }
        .background(Theme.bg)
        .task { if runner.version.isEmpty { await runner.run() } }
    }

    enum DiagStatus { case ok, error, unknown
        var color: Color {
            switch self { case .ok: return Theme.success; case .error: return Theme.error; case .unknown: return Theme.dimText }
        }
        var icon: String {
            switch self { case .ok: return "checkmark.circle.fill"
                          case .error: return "xmark.circle.fill"
                          case .unknown: return "circle" }
        }
    }
}

struct DiagRow: View {
    let label: String
    let value: String
    let status: DoctorPanel.DiagStatus
    var body: some View {
        HStack {
            Image(systemName: status.icon).foregroundColor(status.color)
            Text(label).font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.text).frame(width: 180, alignment: .leading)
            Text(value).font(Font2.mono11).foregroundColor(Theme.dimText)
                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Spacer()
        }
        .padding(8)
        .background(Theme.panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
