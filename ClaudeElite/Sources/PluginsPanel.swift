import SwiftUI
import AppKit

@MainActor
@Observable final class PluginsManager {
    static let shared = PluginsManager()
    var listing: String = ""
    var isLoading = false

    func refresh() async {
        isLoading = true
        listing = await ClaudeCLI.pluginList()
        isLoading = false
    }

    func install(_ spec: String) async -> String {
        let r = try? await ClaudeCLI.run(["plugin", "install", spec], timeout: 120)
        return (r?.stdout ?? "") + (r?.stderr ?? "")
    }

    func update(_ name: String) async -> String {
        let r = try? await ClaudeCLI.run(["plugin", "update", name], timeout: 120)
        return (r?.stdout ?? "") + (r?.stderr ?? "")
    }

    func uninstall(_ name: String) async -> String {
        let r = try? await ClaudeCLI.run(["plugin", "uninstall", name], timeout: 60)
        return (r?.stdout ?? "") + (r?.stderr ?? "")
    }

    func enable(_ name: String) async -> String {
        let r = try? await ClaudeCLI.run(["plugin", "enable", name])
        return (r?.stdout ?? "") + (r?.stderr ?? "")
    }

    func disable(_ name: String) async -> String {
        let r = try? await ClaudeCLI.run(["plugin", "disable", name])
        return (r?.stdout ?? "") + (r?.stderr ?? "")
    }
}

struct PluginsPanel: View {
    @Bindable var mgr = PluginsManager.shared
    @State private var installSpec: String = ""
    @State private var installOutput: String = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "puzzlepiece.extension.fill").foregroundColor(Theme.claudeOrange)
                Text("Plugins").font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                if mgr.isLoading { ProgressView().controlSize(.small).scaleEffect(0.7) }
                Button { Task { await mgr.refresh() } } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }.buttonStyle(.plain)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider().overlay(Theme.divider)

            // Install row
            HStack(spacing: 6) {
                Image(systemName: "plus.circle").foregroundColor(Theme.claudeOrange)
                NativeTextField(placeholder: "plugin@marketplace or git URL",
                                text: $installSpec, monospaced: true)
                    .frame(height: 22).padding(.horizontal, 6)
                    .background(Theme.surfaceBg).clipShape(RoundedRectangle(cornerRadius: 4))
                Button {
                    Task {
                        installOutput = await mgr.install(installSpec)
                        installSpec = ""
                        await mgr.refresh()
                    }
                } label: {
                    Text("Install").padding(.horizontal, 10).padding(.vertical, 4)
                        .background(Theme.claudeOrange).foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain).disabled(installSpec.isEmpty)
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/anthropics/claude-code/issues?q=plugin")!)
                } label: {
                    Label("Marketplace", systemImage: "bag")
                        .font(.system(size: 10))
                }.buttonStyle(.plain)
            }.padding(.horizontal, 10).padding(.vertical, 6)

            Divider().overlay(Theme.divider)

            // Listing
            ScrollView {
                VStack(alignment: .leading) {
                    if mgr.listing.isEmpty {
                        Text("No plugins listed. Click refresh or install one above.")
                            .foregroundColor(Theme.dimText)
                            .font(.system(size: 11, design: .monospaced)).padding()
                    } else {
                        Text(mgr.listing)
                            .font(Font2.mono11)
                            .foregroundColor(Theme.text)
                            .textSelection(.enabled)
                            .padding()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !installOutput.isEmpty {
                Divider().overlay(Theme.divider)
                ScrollView {
                    Text(installOutput).font(Font2.mono11)
                        .foregroundColor(Theme.text)
                        .textSelection(.enabled).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 140).background(Theme.surfaceBg)
            }
        }
        .background(Theme.bg)
        .task { await mgr.refresh() }
    }
}
