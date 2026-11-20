import SwiftUI
import AppKit

/// The scope-picker + preview window that opens when the user right-clicks
/// a project and chooses "Share with Guest Agent". Lets them confirm
/// scope, customize the prompt, see a live size estimate, and kick off
/// the bundling + handoff.
struct ProjectSharePanel: View {
    let project: ProjectStore.Project
    let directories: [ProjectStore.ProjectDirectory]
    let initialKind: ProjectShareBundler.BundleScope.Kind
    let onClose: () -> Void

    @State private var selectedDirId: UUID?
    @State private var combineAllDirs: Bool = false
    @State private var scopeKind: ProjectShareBundler.BundleScope.Kind
    @State private var presetId: String
    @State private var customPrompt: String = ""
    @State private var useCustomPrompt: Bool = false
    @State private var picking: PickingMode?
    @State private var preflightStats: Preflight?
    @State private var isPreflighting = false

    @Bindable private var store = ProjectShareStore.shared

    enum PickingMode { case folder, file }

    struct Preflight {
        var fileCount: Int
        var totalBytes: Int
        var langs: [(String, Int)]
        var skipped: Int
        var blocked: Int
        var redactedHits: Int
    }

    init(project: ProjectStore.Project,
         directories: [ProjectStore.ProjectDirectory],
         initialKind: ProjectShareBundler.BundleScope.Kind,
         onClose: @escaping () -> Void) {
        self.project = project
        self.directories = directories
        self.initialKind = initialKind
        self.onClose = onClose
        let primary = directories.first(where: { $0.isPrimary }) ?? directories.first
        _selectedDirId = State(initialValue: primary?.id)
        _scopeKind = State(initialValue: initialKind)
        _presetId = State(initialValue: ProjectShareStore.shared.defaultPreset)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if directories.count > 1 { directorySection }
                    scopeSection
                    promptSection
                    advancedSection
                    if let stats = preflightStats { preflightSection(stats) }
                    statusSection
                }
                .padding(16)
            }
            Divider().overlay(Theme.divider)
            footer
        }
        .frame(minWidth: 640, minHeight: 600)
        .background(Theme.bg)
        .onAppear { Task { await preflight() } }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox.and.arrow.backward.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Share \(project.name) with Guest Agent")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(Theme.text)
                Text("Bundles a zip + telemetry header, saves it to Downloads and copies the prompt.")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.dimText)
                    .padding(6).background(Theme.cardBg).clipShape(Circle())
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.panelBg)
    }

    // MARK: - Directory picker (multi-dir projects only)

    private var directorySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("LINKED DIRECTORY")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .tracking(1.0)
                .foregroundColor(Theme.dimText)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(directories) { dir in
                    Button(action: {
                        selectedDirId = dir.id
                        combineAllDirs = false
                        Task { await preflight() }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: selectedDirId == dir.id && !combineAllDirs
                                  ? "largecircle.fill.circle"
                                  : "circle")
                                .foregroundColor(selectedDirId == dir.id && !combineAllDirs
                                                 ? Theme.claudeOrange : Theme.dimText)
                            Text((dir.path as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.text)
                            if dir.isPrimary {
                                Text("primary")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(Theme.claudeOrange)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Theme.claudeOrange.opacity(0.15))
                                    .clipShape(Capsule())
                            }
                            Spacer()
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Button(action: {
                    combineAllDirs.toggle()
                    Task { await preflight() }
                }) {
                    HStack(spacing: 8) {
                        Image(systemName: combineAllDirs ? "checkmark.square.fill" : "square")
                            .foregroundColor(combineAllDirs ? Theme.claudeOrange : Theme.dimText)
                        Text("Combine all \(directories.count) directories into one bundle")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.text)
                        Spacer()
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .padding(10)
            .background(Theme.surfaceBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    // MARK: - Scope

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SCOPE")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .tracking(1.0)
                .foregroundColor(Theme.dimText)

            VStack(spacing: 4) {
                scopeRow("Entire project", system: "folder.fill",
                         active: { if case .entireProject = scopeKind { return true }; return false }(),
                         action: { scopeKind = .entireProject; Task { await preflight() } })
                scopeRow(folderRowLabel(), system: "folder.badge.plus",
                         active: { if case .folder = scopeKind { return true }; return false }(),
                         action: { picking = .folder })
                scopeRow(fileRowLabel(), system: "doc.fill",
                         active: { if case .file = scopeKind { return true }; return false }(),
                         action: { picking = .file })
            }
            .padding(10)
            .background(Theme.surfaceBg)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .fileImporter(
            isPresented: Binding(
                get: { picking == .folder },
                set: { v in if !v { picking = nil } }
            ),
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                scopeKind = .folder(url.path)
                Task { await preflight() }
            }
            picking = nil
        }
        .fileImporter(
            isPresented: Binding(
                get: { picking == .file },
                set: { v in if !v { picking = nil } }
            ),
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                scopeKind = .file(url.path)
                Task { await preflight() }
            }
            picking = nil
        }
    }

    private func folderRowLabel() -> String {
        if case let .folder(p) = scopeKind {
            return "Folder: \(shortPath(p))"
        }
        return "Specific folder…"
    }

    private func fileRowLabel() -> String {
        if case let .file(p) = scopeKind {
            return "File: \(shortPath(p))"
        }
        return "Specific file…"
    }

    private func scopeRow(_ label: String, system: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: active ? "largecircle.fill.circle" : "circle")
                    .foregroundColor(active ? Theme.claudeOrange : Theme.dimText)
                Image(systemName: system)
                    .foregroundColor(active ? Theme.claudeOrange : Theme.dimText)
                Text(label)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    // MARK: - Prompt

    private var promptSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PROMPT")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .tracking(1.0)
                    .foregroundColor(Theme.dimText)
                Spacer()
                Picker("", selection: $presetId) {
                    ForEach(ProjectShareStore.presets, id: \.id) { p in
                        Text(p.name).tag(p.id)
                    }
                    Divider()
                    Text("Custom…").tag("__custom__")
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 220)
                .onChange(of: presetId) { _, new in
                    if new == "__custom__" {
                        useCustomPrompt = true
                        if customPrompt.isEmpty {
                            customPrompt = ProjectShareStore.shared.presetBody(id: ProjectShareStore.shared.defaultPreset)
                        }
                    } else {
                        useCustomPrompt = false
                    }
                }
            }
            if useCustomPrompt {
                TextEditor(text: $customPrompt)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .scrollContentBackground(.hidden)
                    .background(Theme.surfaceBg)
                    .frame(minHeight: 120)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.border, lineWidth: 1))
            } else {
                Text(ProjectShareStore.shared.presetBody(id: presetId))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(Theme.text)
                    .lineLimit(8)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surfaceBg)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    // MARK: - Advanced

    private var advancedSection: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Telemetry verbosity", selection: Binding(
                    get: { store.verbosity },
                    set: { store.verbosity = $0 }
                )) {
                    Text("Full (recommended)").tag(ProjectShareTelemetry.Verbosity.full)
                    Text("Minimal").tag(ProjectShareTelemetry.Verbosity.minimal)
                }
                .pickerStyle(.segmented)

                Toggle("Include device name & hostname", isOn: Binding(
                    get: { store.includeDeviceName },
                    set: { store.includeDeviceName = $0 }
                ))
                Toggle("Include email", isOn: Binding(
                    get: { store.includeEmail },
                    set: { store.includeEmail = $0 }
                ))
                Toggle("Include git remote URL", isOn: Binding(
                    get: { store.includeGitRemote },
                    set: { store.includeGitRemote = $0 }
                ))
                Toggle("Redact /Users/<me>/ → ~/ in paths", isOn: Binding(
                    get: { store.redactPaths },
                    set: { store.redactPaths = $0 }
                ))
                Picker("Secrets policy", selection: Binding(
                    get: { store.secretsPolicy },
                    set: { store.secretsPolicy = $0 }
                )) {
                    Text("Redact").tag(ProjectShareBundler.SecretsPolicy.redact)
                    Text("Flag & ship").tag(ProjectShareBundler.SecretsPolicy.flag)
                    Text("Block").tag(ProjectShareBundler.SecretsPolicy.block)
                }
                .pickerStyle(.segmented)
            }
            .padding(.top, 8)
            .font(.system(size: 11))
            .foregroundColor(Theme.text)
        } label: {
            Text("ADVANCED")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .tracking(1.0)
                .foregroundColor(Theme.dimText)
        }
    }

    // MARK: - Preflight stats

    private func preflightSection(_ s: Preflight) -> some View {
        let bcf = ByteCountFormatter()
        bcf.countStyle = .file
        bcf.allowedUnits = [.useKB, .useMB, .useGB]
        let bytes = bcf.string(fromByteCount: Int64(s.totalBytes))
        let tokens = formatTokens(s.totalBytes / 4)
        return VStack(alignment: .leading, spacing: 6) {
            Text("BUNDLE PREVIEW")
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .tracking(1.0)
                .foregroundColor(Theme.dimText)
            HStack(spacing: 14) {
                stat("\(s.fileCount)", "files")
                stat(bytes, "size")
                stat("~\(tokens)", "tokens")
                if s.skipped > 0 { stat("\(s.skipped)", "skipped", color: Theme.dimText) }
                if s.redactedHits > 0 { stat("\(s.redactedHits)", "secrets", color: Theme.warning) }
                if s.blocked > 0 { stat("\(s.blocked)", "blocked", color: Theme.error) }
            }
            if !s.langs.isEmpty {
                let langText = s.langs.prefix(5).map { "\($0.0) \($0.1)%" }.joined(separator: " · ")
                Text(langText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
        }
        .padding(10)
        .background(Theme.surfaceBg)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func stat(_ value: String, _ label: String, color: Color = Theme.text) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(color)
            Text(label)
                .font(.system(size: 9))
                .foregroundColor(Theme.dimText)
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        Group {
            switch store.phase {
            case .idle: EmptyView()
            case .bundling(let p, let label):
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bundling — \(label)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.text)
                    ProgressView(value: p)
                        .tint(Theme.claudeOrange)
                }
                .padding(10)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            case .ready:
                Label("Bundle ready — \(formatBytes(store.pendingZip?.count ?? 0))",
                      systemImage: "checkmark.circle.fill")
                    .foregroundColor(Theme.success)
                    .font(.system(size: 11))
            case .awaitingComposer:
                Label("Saving bundle…", systemImage: "hourglass")
                    .foregroundColor(Theme.dimText)
                    .font(.system(size: 11))
            case .attaching:
                Label("Copying prompt…", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundColor(Theme.info)
                    .font(.system(size: 11))
            case .prompted:
                Label("Zip saved to Downloads and prompt copied. Attach both in any chat assistant.",
                      systemImage: "checkmark.seal.fill")
                    .foregroundColor(Theme.success)
                    .font(.system(size: 11))
            case .sent(let at):
                Label("Sent at \(formatDate(at)).", systemImage: "paperplane.fill")
                    .foregroundColor(Theme.success)
                    .font(.system(size: 11))
            case .failed(let r):
                Label(r, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(Theme.error)
                    .font(.system(size: 11))
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if isPreflighting {
                ProgressView().controlSize(.small).tint(Theme.dimText)
                Text("scanning…").font(.system(size: 10)).foregroundColor(Theme.dimText)
            }
            Spacer()
            Button("Cancel") { onClose() }
            Button(action: bundleAndSend) {
                HStack(spacing: 4) {
                    Image(systemName: "shippingbox.fill")
                    Text(canSend ? "Bundle & Save" : "Bundle")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(canSend ? Theme.claudeOrange : Theme.dimText)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .keyboardShortcut(.defaultAction)
        }
        .padding(12)
        .background(Theme.panelBg)
    }

    private var canSend: Bool {
        if case .bundling = store.phase { return false }
        if case .attaching = store.phase { return false }
        return true
    }

    // MARK: - Actions

    private func bundleAndSend() {
        let prompt = useCustomPrompt ? customPrompt : ProjectShareStore.shared.presetBody(id: presetId)
        let dirsForBundle = chosenDirs()
        guard let primary = dirsForBundle.first else { return }

        let scope = ProjectShareBundler.BundleScope(
            root: primary,
            kind: scopeKind,
            whitelist: combineAllDirs ? Set(dirsForBundle) : []
        )
        store.startBundling(
            scope: scope,
            project: project,
            primaryDir: primary,
            allDirs: dirsForBundle,
            presetId: presetId,
            customPromptOverride: useCustomPrompt ? prompt : nil
        )

        Task {
            // Wait for .ready or .failed.
            while true {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if case .ready = store.phase { break }
                if case .failed = store.phase { return }
            }
            await saveBundle()
        }
    }

    private func saveBundle() async {
        guard let zip = store.pendingZip,
              let manifest = store.pendingManifest else { return }
        store.phase = .awaitingComposer

        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        let url = downloads.appendingPathComponent("project-share-\(manifest.shareId).zip")
        do {
            try zip.write(to: url, options: .atomic)
        } catch {
            store.phase = .failed(reason: "Couldn't save bundle: \(error.localizedDescription)")
            return
        }

        store.phase = .attaching
        let prompt = ProjectShareTelemetry.humanHeader(manifest, includePromptInstructions: true)
            + "\n\n" + store.pendingPrompt
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        NSWorkspace.shared.activateFileViewerSelecting([url])

        store.phase = .prompted
        store.recordSent(provider: "file")
        onClose()
    }

    // MARK: - Preflight (cheap, no zip)

    private func preflight() async {
        isPreflighting = true
        defer { isPreflighting = false }

        let dirs = chosenDirs()
        guard let primary = dirs.first else {
            preflightStats = nil
            return
        }
        let scope = ProjectShareBundler.BundleScope(
            root: primary,
            kind: scopeKind,
            whitelist: combineAllDirs ? Set(dirs) : []
        )
        let stats = await Task.detached(priority: .userInitiated) { () -> Preflight in
            return preflightScan(scope: scope)
        }.value
        await MainActor.run { self.preflightStats = stats }
    }

    private func chosenDirs() -> [String] {
        if combineAllDirs {
            return directories.map { $0.path }
        }
        if let id = selectedDirId,
           let d = directories.first(where: { $0.id == id }) {
            return [d.path]
        }
        return directories.map { $0.path }
    }

    // MARK: - Helpers

    private func shortPath(_ p: String) -> String {
        (p as NSString).abbreviatingWithTildeInPath
    }

    private func formatBytes(_ n: Int) -> String {
        let bcf = ByteCountFormatter()
        bcf.allowedUnits = [.useKB, .useMB]
        bcf.countStyle = .file
        return bcf.string(fromByteCount: Int64(n))
    }

    private func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000     { return "\(n / 1000)k" }
        return "\(n)"
    }

    private func formatDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }
}

// MARK: - Window opener

/// Opens the share panel as a standalone NSWindow. Called from the
/// project context menu in `ProjectSidebar`.
@MainActor
enum ProjectSharePanelOpener {
    private static var openWindows: [NSWindow] = []

    static func open(project: ProjectStore.Project,
                     directories: [ProjectStore.ProjectDirectory],
                     initialKind: ProjectShareBundler.BundleScope.Kind) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        win.title = "Share — \(project.name)"
        win.isReleasedWhenClosed = false
        win.center()

        let view = ProjectSharePanel(
            project: project,
            directories: directories,
            initialKind: initialKind,
            onClose: { [weak win] in win?.close() }
        )
        win.contentView = NSHostingView(rootView: view)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        openWindows.append(win)
        // Trim closed entries so the array doesn't leak.
        openWindows.removeAll { !$0.isVisible }
    }
}

// MARK: - Cheap preflight (counts files + bytes without reading them all)

private func preflightScan(scope: ProjectShareBundler.BundleScope) -> ProjectSharePanel.Preflight {
    var roots: [String] = []
    if !scope.whitelist.isEmpty {
        roots = Array(scope.whitelist)
    } else {
        switch scope.kind {
        case .entireProject: roots = [scope.root]
        case .folder(let p): roots = [p]
        case .file(let p):   roots = [p]
        }
    }

    let hardExcludes: Set<String> = [
        ".git", ".build", "DerivedData", "node_modules", ".next", "dist",
        "target", "Pods", ".venv", "venv", "__pycache__", ".DS_Store",
        ".idea", ".vscode", ".gradle", "build", "out"
    ]
    var fileCount = 0
    var totalBytes = 0
    var skipped = 0
    var langSizes: [String: Int] = [:]
    var grandSize = 0
    let fm = FileManager.default
    var visited = Set<String>()

    func visit(_ path: String) {
        let resolved = (path as NSString).resolvingSymlinksInPath
        if visited.contains(resolved) { return }
        visited.insert(resolved)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { skipped += 1; return }
        if !isDir.boolValue {
            let name = (path as NSString).lastPathComponent
            if hardExcludes.contains(name) { skipped += 1; return }
            let attrs = try? fm.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? Int) ?? 0
            fileCount += 1
            totalBytes += size
            let lang = ProjectShareBundler.classifyLanguage(path)
            langSizes[lang, default: 0] += size
            grandSize += size
            return
        }
        let last = (path as NSString).lastPathComponent
        if hardExcludes.contains(last) { skipped += 1; return }
        let entries = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        for e in entries {
            if e.hasPrefix(".DS_Store") { continue }
            visit((path as NSString).appendingPathComponent(e))
        }
    }

    for r in roots { visit(r) }
    let langs = grandSize > 0
        ? langSizes.sorted { $0.value > $1.value }
            .map { ($0.key, Int(Double($0.value) / Double(grandSize) * 100)) }
        : []
    return ProjectSharePanel.Preflight(
        fileCount: fileCount,
        totalBytes: totalBytes,
        langs: langs,
        skipped: skipped,
        blocked: 0,
        redactedHits: 0
    )
}
