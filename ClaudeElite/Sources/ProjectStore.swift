import Foundation
import SQLite3
import SwiftUI
import AppKit

/// Project grouping layer on top of SessionStore.
///
/// A Project is a named, icon-branded container that owns one or more
/// working directories. Every session lives under exactly one project
/// (nullable in the DB, but the sidebar creates implicit projects on
/// demand so every cwd maps to something visible).
///
/// Projects are persisted in the same sqlite file as sessions; this
/// store opens its own connection for clean separation of concerns.
@MainActor
@Observable final class ProjectStore {
    static let shared = ProjectStore()

    private var db: OpaquePointer?

    /// All known projects, sorted by sortOrder then name.
    var projects: [Project] = []
    /// Directories per project, keyed by projectId.
    var directories: [UUID: [ProjectDirectory]] = [:]
    /// In-memory cache of rendered icon NSImages keyed by projectId.
    var iconCache: [UUID: NSImage] = [:]

    struct Project: Identifiable, Equatable {
        let id: UUID
        var name: String
        var colorHex: String
        var iconPath: String?
        var iconSource: String          // "auto" | "custom" | "fallback"
        var isCollapsed: Bool
        var sortOrder: Int
        var isImplicit: Bool            // auto-created from a cwd, never renamed
        var createdAt: Date
        var updatedAt: Date
    }

    struct ProjectDirectory: Identifiable, Equatable {
        let id: UUID
        let projectId: UUID
        var path: String
        var isPrimary: Bool
        var addedAt: Date
    }

    private var dbPath: String {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sessions.sqlite").path
    }

    /// Directory where we persist custom-uploaded + auto-cached project icons.
    static var iconsDir: URL {
        let fm = FileManager.default
        let support = DemoMode.supportRoot
            .appendingPathComponent("project-icons", isDirectory: true)
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        return support
    }

    init() {
        openDb()
        createSchema()
        loadAll()
    }

    private func openDb() {
        if sqlite3_open(dbPath, &db) != SQLITE_OK {
            print("[ProjectStore] failed to open db at \(dbPath)")
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA foreign_keys=ON;", nil, nil, nil)
    }

    private func createSchema() {
        let projects = """
        CREATE TABLE IF NOT EXISTS projects (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            color_hex TEXT NOT NULL,
            icon_path TEXT,
            icon_source TEXT NOT NULL DEFAULT 'fallback',
            is_collapsed INTEGER NOT NULL DEFAULT 0,
            sort_order INTEGER NOT NULL DEFAULT 0,
            is_implicit INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        let dirs = """
        CREATE TABLE IF NOT EXISTS project_directories (
            id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            path TEXT NOT NULL UNIQUE,
            is_primary INTEGER NOT NULL DEFAULT 0,
            added_at REAL NOT NULL,
            FOREIGN KEY(project_id) REFERENCES projects(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_projdir_project ON project_directories(project_id);
        """
        sqlite3_exec(db, projects, nil, nil, nil)
        sqlite3_exec(db, dirs, nil, nil, nil)
        // Session column for project assignment (additive migration; fails silently if exists).
        sqlite3_exec(db, "ALTER TABLE sessions ADD COLUMN project_id TEXT;", nil, nil, nil)
    }

    // MARK: - Load

    func loadAll() {
        loadProjects()
        loadDirectories()
    }

    private func loadProjects() {
        projects.removeAll()
        let sql = """
        SELECT id, name, color_hex, icon_path, icon_source, is_collapsed, sort_order,
               is_implicit, created_at, updated_at
        FROM projects
        ORDER BY sort_order ASC, name COLLATE NOCASE ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let name = String(cString: sqlite3_column_text(stmt, 1))
            let color = String(cString: sqlite3_column_text(stmt, 2))
            let iconPath = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            let iconSource = String(cString: sqlite3_column_text(stmt, 4))
            let collapsed = sqlite3_column_int(stmt, 5) != 0
            let sortOrder = Int(sqlite3_column_int(stmt, 6))
            let implicit = sqlite3_column_int(stmt, 7) != 0
            let createdAt = sqlite3_column_double(stmt, 8)
            let updatedAt = sqlite3_column_double(stmt, 9)
            if let uuid = UUID(uuidString: idStr) {
                projects.append(Project(
                    id: uuid, name: name, colorHex: color,
                    iconPath: iconPath, iconSource: iconSource,
                    isCollapsed: collapsed, sortOrder: sortOrder,
                    isImplicit: implicit,
                    createdAt: Date(timeIntervalSince1970: createdAt),
                    updatedAt: Date(timeIntervalSince1970: updatedAt)
                ))
            }
        }
    }

    private func loadDirectories() {
        directories.removeAll()
        let sql = "SELECT id, project_id, path, is_primary, added_at FROM project_directories;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let idStr = String(cString: sqlite3_column_text(stmt, 0))
            let pidStr = String(cString: sqlite3_column_text(stmt, 1))
            let path = String(cString: sqlite3_column_text(stmt, 2))
            let primary = sqlite3_column_int(stmt, 3) != 0
            let added = sqlite3_column_double(stmt, 4)
            guard let id = UUID(uuidString: idStr),
                  let pid = UUID(uuidString: pidStr) else { continue }
            let d = ProjectDirectory(
                id: id, projectId: pid, path: path,
                isPrimary: primary,
                addedAt: Date(timeIntervalSince1970: added)
            )
            directories[pid, default: []].append(d)
        }
    }

    // MARK: - Lookup

    func project(for id: UUID) -> Project? {
        projects.first(where: { $0.id == id })
    }

    /// Returns the project that owns this cwd, or nil.
    func projectForCwd(_ path: String) -> Project? {
        let norm = Self.normalize(path)
        for (_, list) in directories {
            if list.contains(where: { Self.normalize($0.path) == norm }) {
                if let match = list.first(where: { Self.normalize($0.path) == norm }) {
                    return project(for: match.projectId)
                }
            }
        }
        return nil
    }

    /// Ensure there's a project for this cwd. Returns the project id.
    /// If no existing project owns the path, creates an implicit one.
    @discardableResult
    func ensureProjectForCwd(_ path: String) -> UUID {
        if let p = projectForCwd(path) { return p.id }
        let name = Self.humanNameForPath(path)
        let color = Self.pickColor(for: path)
        let project = createProject(name: name, colorHex: color, isImplicit: true)
        addDirectory(path, to: project.id, isPrimary: true)
        scheduleIconResolution(projectId: project.id, cwd: path)
        return project.id
    }

    /// Kick off icon detection on the main actor after a short delay so we
    /// don't block startup when many projects are being created at once.
    private func scheduleIconResolution(projectId: UUID, cwd: String) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard ProjectStore.shared.project(for: projectId)?.iconSource != "custom" else { return }
            guard let resolved = IconResolver.resolve(cwd: cwd) else { return }
            guard let url = Self.saveAutoIcon(data: resolved.data, projectId: projectId) else { return }
            ProjectStore.shared.setIconPath(url.path, source: "auto", for: projectId)
        }
    }

    // MARK: - Mutations

    @discardableResult
    func createProject(name: String, colorHex: String, isImplicit: Bool = false) -> Project {
        let id = UUID()
        let now = Date()
        let maxOrder = (projects.map { $0.sortOrder }.max() ?? 0) + 1
        let project = Project(
            id: id, name: name, colorHex: colorHex,
            iconPath: nil, iconSource: "fallback",
            isCollapsed: false, sortOrder: maxOrder,
            isImplicit: isImplicit,
            createdAt: now, updatedAt: now
        )
        let sql = """
        INSERT INTO projects(id, name, color_hex, icon_path, icon_source,
                             is_collapsed, sort_order, is_implicit, created_at, updated_at)
        VALUES (?, ?, ?, NULL, 'fallback', 0, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, colorHex, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 4, Int32(maxOrder))
        sqlite3_bind_int(stmt, 5, isImplicit ? 1 : 0)
        sqlite3_bind_double(stmt, 6, now.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 7, now.timeIntervalSince1970)
        sqlite3_step(stmt)
        projects.append(project)
        projects.sort { ($0.sortOrder, $0.name.lowercased()) < ($1.sortOrder, $1.name.lowercased()) }
        return project
    }

    func renameProject(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        exec("UPDATE projects SET name=?, is_implicit=0, updated_at=? WHERE id=?;", binds: [
            .text(trimmed),
            .double(Date().timeIntervalSince1970),
            .text(id.uuidString)
        ])
        if let idx = projects.firstIndex(where: { $0.id == id }) {
            projects[idx].name = trimmed
            projects[idx].isImplicit = false
            projects[idx].updatedAt = Date()
        }
    }

    func setColor(_ hex: String, for id: UUID) {
        exec("UPDATE projects SET color_hex=?, updated_at=? WHERE id=?;", binds: [
            .text(hex),
            .double(Date().timeIntervalSince1970),
            .text(id.uuidString)
        ])
        if let idx = projects.firstIndex(where: { $0.id == id }) {
            projects[idx].colorHex = hex
        }
    }

    func setIconPath(_ path: String?, source: String, for id: UUID) {
        let sql = "UPDATE projects SET icon_path=?, icon_source=?, updated_at=? WHERE id=?;"
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        if let p = path {
            sqlite3_bind_text(stmt, 1, p, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, source, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 4, id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
        if let idx = projects.firstIndex(where: { $0.id == id }) {
            projects[idx].iconPath = path
            projects[idx].iconSource = source
        }
        iconCache.removeValue(forKey: id)
    }

    func toggleCollapsed(_ id: UUID) {
        guard let idx = projects.firstIndex(where: { $0.id == id }) else { return }
        let newVal = !projects[idx].isCollapsed
        exec("UPDATE projects SET is_collapsed=? WHERE id=?;", binds: [
            .int(newVal ? 1 : 0),
            .text(id.uuidString)
        ])
        projects[idx].isCollapsed = newVal
    }

    func setSortOrder(_ order: [UUID]) {
        for (i, id) in order.enumerated() {
            exec("UPDATE projects SET sort_order=? WHERE id=?;", binds: [
                .int(Int32(i)),
                .text(id.uuidString)
            ])
            if let idx = projects.firstIndex(where: { $0.id == id }) {
                projects[idx].sortOrder = i
            }
        }
        projects.sort { ($0.sortOrder, $0.name.lowercased()) < ($1.sortOrder, $1.name.lowercased()) }
    }

    func deleteProject(_ id: UUID) {
        // Unassign sessions first.
        exec("UPDATE sessions SET project_id=NULL WHERE project_id=?;", binds: [.text(id.uuidString)])
        exec("DELETE FROM project_directories WHERE project_id=?;", binds: [.text(id.uuidString)])
        exec("DELETE FROM projects WHERE id=?;", binds: [.text(id.uuidString)])
        projects.removeAll(where: { $0.id == id })
        directories.removeValue(forKey: id)
        iconCache.removeValue(forKey: id)
    }

    // MARK: - Directories

    @discardableResult
    func addDirectory(_ path: String, to projectId: UUID, isPrimary: Bool = false) -> ProjectDirectory? {
        let norm = Self.normalize(path)
        // If this path is already linked to a different project, move it.
        if let existing = directories.values.flatMap({ $0 }).first(where: { Self.normalize($0.path) == norm }) {
            if existing.projectId != projectId {
                exec("UPDATE project_directories SET project_id=?, is_primary=? WHERE id=?;", binds: [
                    .text(projectId.uuidString),
                    .int(isPrimary ? 1 : 0),
                    .text(existing.id.uuidString)
                ])
                loadDirectories()
            }
            return directories[projectId]?.first(where: { Self.normalize($0.path) == norm })
        }
        let id = UUID()
        let now = Date()
        exec("""
            INSERT INTO project_directories(id, project_id, path, is_primary, added_at)
            VALUES (?, ?, ?, ?, ?);
            """, binds: [
                .text(id.uuidString),
                .text(projectId.uuidString),
                .text(norm),
                .int(isPrimary ? 1 : 0),
                .double(now.timeIntervalSince1970)
            ])
        let dir = ProjectDirectory(id: id, projectId: projectId, path: norm,
                                   isPrimary: isPrimary, addedAt: now)
        directories[projectId, default: []].append(dir)
        return dir
    }

    func removeDirectory(_ dirId: UUID) {
        exec("DELETE FROM project_directories WHERE id=?;", binds: [.text(dirId.uuidString)])
        for (pid, var list) in directories {
            list.removeAll(where: { $0.id == dirId })
            directories[pid] = list
        }
    }

    /// Flip the is_primary flag: make `dirId` primary, everyone else in the project non-primary.
    func setPrimaryDirectory(_ dirId: UUID, for projectId: UUID) {
        exec("UPDATE project_directories SET is_primary=0 WHERE project_id=?;",
             binds: [.text(projectId.uuidString)])
        exec("UPDATE project_directories SET is_primary=1 WHERE id=?;",
             binds: [.text(dirId.uuidString)])
        if var list = directories[projectId] {
            for i in list.indices {
                list[i].isPrimary = (list[i].id == dirId)
            }
            directories[projectId] = list
        }
    }

    func primaryDirectory(for projectId: UUID) -> ProjectDirectory? {
        let list = directories[projectId] ?? []
        return list.first(where: { $0.isPrimary }) ?? list.first
    }

    // MARK: - Session <-> Project assignment

    /// Set or clear a session's project assignment.
    func assignSession(_ sessionId: UUID, to projectId: UUID?) {
        let sql = "UPDATE sessions SET project_id=? WHERE id=?;"
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        if let p = projectId {
            sqlite3_bind_text(stmt, 1, p.uuidString, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, sessionId.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    // MARK: - Icon loading

    /// Load (possibly cached) NSImage for a project. Falls back to nil if no icon.
    func iconImage(for project: Project) -> NSImage? {
        if let cached = iconCache[project.id] { return cached }
        guard let path = project.iconPath, FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        iconCache[project.id] = img
        return img
    }

    /// Persist user-picked custom icon from any NSImage (png/jpg/icns). Returns saved path.
    @discardableResult
    func saveCustomIcon(_ image: NSImage, for projectId: UUID) -> URL? {
        let size = CGSize(width: 256, height: 256)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .calibratedRGB,
            bytesPerRow: 0, bitsPerPixel: 32
        )
        guard let rep else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        guard let pngData = rep.representation(using: .png, properties: [:]) else { return nil }
        let url = Self.iconsDir.appendingPathComponent("\(projectId.uuidString)_custom.png")
        try? pngData.write(to: url, options: .atomic)
        setIconPath(url.path, source: "custom", for: projectId)
        return url
    }

    /// Save auto-detected icon PNG data to the icons dir, returns URL.
    static func saveAutoIcon(data: Data, projectId: UUID) -> URL? {
        let url = iconsDir.appendingPathComponent("\(projectId.uuidString)_auto.png")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Discard any custom-uploaded icon and re-run auto-detection. The
    /// project falls back to whatever IconResolver produces — for generic
    /// directories that's the system folder glyph.
    func resetIconToAutoDetected(for projectId: UUID) {
        // Delete any cached custom PNG we wrote for this project.
        let fm = FileManager.default
        let customPath = Self.iconsDir.appendingPathComponent("\(projectId.uuidString)_custom.png")
        try? fm.removeItem(at: customPath)
        iconCache.removeValue(forKey: projectId)
        // Clear the stored path + source so refreshAutoIcon will re-populate.
        setIconPath(nil, source: "fallback", for: projectId)
        refreshAutoIcon(for: projectId, overrideCustom: true)
    }

    /// One-shot icon re-detection across all non-custom projects. Keyed by a
    /// version marker in UserDefaults so it only runs once per user per bump.
    func migrateIconsIfNeeded() {
        let key = "projectIconsMigration_v4_installedAppFirst"
        if UserDefaults.standard.bool(forKey: key) { return }
        UserDefaults.standard.set(true, forKey: key)
        for p in projects where p.iconSource != "custom" {
            refreshAutoIcon(for: p.id)
        }
    }

    /// Re-run auto-detection on a project (respects custom overrides by default).
    func refreshAutoIcon(for projectId: UUID, overrideCustom: Bool = false) {
        guard let p = project(for: projectId) else { return }
        if !overrideCustom && p.iconSource == "custom" { return }
        guard let dir = primaryDirectory(for: projectId)?.path else { return }
        Task { @MainActor in
            guard let resolved = IconResolver.resolve(cwd: dir) else { return }
            guard let url = Self.saveAutoIcon(data: resolved.data, projectId: projectId) else { return }
            ProjectStore.shared.setIconPath(url.path, source: "auto", for: projectId)
        }
    }

    // MARK: - Helpers

    static func normalize(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func humanNameForPath(_ path: String) -> String {
        let norm = normalize(path)
        let last = (norm as NSString).lastPathComponent
        // Strip ".app" if it's an app bundle path
        if last.hasSuffix(".app") { return String(last.dropLast(4)) }
        return last.isEmpty ? norm : last
    }

    /// Deterministic color picker so the same path always gets the same color.
    static func pickColor(for seed: String) -> String {
        let palette = [
            "D97757", // claude orange
            "C9825A", "B26B4B", "E09E73", "6BA3E0", "5FB56B",
            "E0A84B", "C678DD", "56B6C2", "E26B6B", "9B7EDE",
            "4FC3B2", "F18CAB", "8FA96E", "D4A574", "7FB3D5"
        ]
        var h: UInt64 = 1469598103934665603
        for b in seed.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return palette[Int(h % UInt64(palette.count))]
    }

    // MARK: - SQL helpers

    private enum Bind {
        case text(String)
        case int(Int32)
        case double(Double)
    }

    private func exec(_ sql: String, binds: [Bind]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let v):  sqlite3_bind_int(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            }
        }
        sqlite3_step(stmt)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
