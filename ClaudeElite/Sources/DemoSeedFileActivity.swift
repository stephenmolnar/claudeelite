import Foundation
import SQLite3

private let SQLITE_TRANSIENT_EXTRAS = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Second seeding pass, behind its own marker so a demo container seeded
/// before it existed picks it up on the next launch without a reset. It works
/// purely from the rows already in sessions.sqlite, so fresh and older
/// containers end up identical.
///
///  - Opus 5.5 is the agent: session defaults, per-event models, and the
///    turn signature's cost label (older seeds left it blank).
///  - The project sidebar gets a mock source tree on disk (inside the demo
///    container, via `DemoMode.diskPath`) plus touches and revisions derived
///    from each transcript's own Read/Grep/Edit/Write calls, so it stops
///    reading "0 touched · 0 edited".
extension DemoSeeder {

    static let demoModel = "claude-opus-5-5"

    private static var extrasMarker: URL {
        DemoMode.supportRoot.appendingPathComponent(".seeded-extras-v1")
    }

    static func seedExtrasIfNeeded() {
        guard DemoMode.isActive else { return }
        guard !FileManager.default.fileExists(atPath: extrasMarker.path) else { return }

        var db: OpaquePointer?
        let path = DemoMode.supportRoot.appendingPathComponent("sessions.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { return }
        defer { sqlite3_close(db) }

        upgradeModels(db)
        fillSignatureCosts(db)
        seedFileActivity(db)

        var defaults = SessionDefaultsStore.shared.defaults
        defaults.model = demoModel
        SessionDefaultsStore.shared.defaults = defaults

        let settings = (DemoMode.claudeHome as NSString).appendingPathComponent("settings.json")
        if let text = try? String(contentsOfFile: settings, encoding: .utf8) {
            try? text.replacingOccurrences(of: "\"claude-opus-5\"", with: "\"\(demoModel)\"")
                .write(toFile: settings, atomically: true, encoding: .utf8)
        }

        try? Data().write(to: extrasMarker)
    }

    // MARK: - Models + signatures

    private static func upgradeModels(_ db: OpaquePointer?) {
        sqlite3_exec(db, "UPDATE events SET model = 'claude-opus-5-5' WHERE model = 'claude-opus-5';", nil, nil, nil)
        sqlite3_exec(db, "UPDATE events SET model = 'claude-sonnet-5-5' WHERE model = 'claude-sonnet-5';", nil, nil, nil)
    }

    /// Older seeds wrote turnResult rows with no text, so the signature had no
    /// cost label. Estimate one from the stored token counts.
    private static func fillSignatureCosts(_ db: OpaquePointer?) {
        var rows: [(id: String, cost: Double)] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, stats FROM events WHERE kind = 'turnResult' AND text = '';"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idC = sqlite3_column_text(stmt, 0) else { continue }
                var p = 0, r = 0, c = 0
                if let sc = sqlite3_column_text(stmt, 1),
                   let data = String(cString: sc).data(using: .utf8),
                   let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    p = d["p"] as? Int ?? 0; r = d["r"] as? Int ?? 0; c = d["c"] as? Int ?? 0
                }
                let cost = Double(p) * 5 / 1e6 + Double(r) * 25 / 1e6 + Double(c) * 0.5 / 1e6
                rows.append((String(cString: idC), cost))
            }
        }
        sqlite3_finalize(stmt)

        for row in rows {
            var up: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE events SET text = ? WHERE id = ?;", -1, &up, nil) == SQLITE_OK
            else { continue }
            sqlite3_bind_text(up, 1, String(format: "$%.4f", row.cost), -1, SQLITE_TRANSIENT_EXTRAS)
            sqlite3_bind_text(up, 2, row.id, -1, SQLITE_TRANSIENT_EXTRAS)
            sqlite3_step(up)
            sqlite3_finalize(up)
        }
    }

    // MARK: - File activity

    private struct Step {
        let sessionId: UUID
        let root: String
        let kind: String
        let tool: String
        let input: String
        let ts: Date
        let eventId: String
    }

    private static func seedFileActivity(_ db: OpaquePointer?) {
        let steps = loadSteps(db)
        guard !steps.isEmpty else { return }

        // Every file each project mentions, plus the scaffolding any real repo
        // of that kind would have, so the full-tree view isn't three files.
        var filesByRoot: [String: Set<String>] = [:]
        for s in steps where s.kind == "toolUse" {
            if ["Read", "Edit", "Write"].contains(s.tool), isPathLike(s.input) {
                filesByRoot[s.root, default: []].insert(s.input)
            }
        }
        for s in steps where filesByRoot[s.root] == nil { filesByRoot[s.root] = [] }
        for (root, files) in filesByRoot {
            filesByRoot[root] = files.union(scaffold(for: files, root: root))
        }

        // Files whose first appearance is a Write didn't exist before it.
        var firstTool: [String: String] = [:]
        for s in steps where s.kind == "toolUse" && isPathLike(s.input) {
            let key = s.root + "\u{1}" + s.input
            if firstTool[key] == nil { firstTool[key] = s.tool }
        }
        var current: [String: String] = [:]
        for (root, files) in filesByRoot {
            for rel in files where firstTool[root + "\u{1}" + rel] != "Write" && !isBinary(rel) {
                current[root + "\u{1}" + rel] = mockContents(rel, root: root)
            }
        }

        let store = FileActivityStore.shared
        var turnBySession: [UUID: String] = [:]
        var openedSessions: Set<UUID> = []
        var editCount: [String: Int] = [:]

        func touch(_ s: Step, _ rel: String, _ action: FileAction, at ts: Date? = nil) {
            store.seedDemoTouch(FileTouch(
                id: UUID().uuidString, sessionId: s.sessionId, toolUseId: nil,
                ts: ts ?? s.ts, root: s.root, relPath: rel, tool: s.tool,
                action: action, status: .ok, detail: ""))
        }

        for s in steps {
            if s.kind == "userMessage" {
                turnBySession[s.sessionId] = s.eventId
                // An agent's first move in a repo is orienting itself.
                if !openedSessions.contains(s.sessionId) {
                    openedSessions.insert(s.sessionId)
                    let files = filesByRoot[s.root] ?? []
                    let orient = ["README.md", "package.json", "pyproject.toml", "go.mod"]
                        .filter { files.contains($0) }
                    for (i, rel) in orient.enumerated() where Double.random(in: 0...1) < 0.75 {
                        let t = Step(sessionId: s.sessionId, root: s.root, kind: "toolUse",
                                     tool: "Read", input: rel, ts: s.ts, eventId: s.eventId)
                        touch(t, rel, .read, at: s.ts.addingTimeInterval(4 + Double(i) * 3))
                    }
                }
                continue
            }

            switch s.tool {
            case "Read" where isPathLike(s.input):
                touch(s, s.input, .read)

            case "Grep", "Glob":
                guard let dir = grepDirectory(s.input) else { continue }
                let hits = (filesByRoot[s.root] ?? []).filter { $0.hasPrefix(dir + "/") }.sorted()
                for rel in hits.prefix(4) { touch(s, rel, .search) }

            case "Edit", "Write":
                guard isPathLike(s.input) else { continue }
                let rel = s.input
                let key = s.root + "\u{1}" + rel
                let before = current[key]
                let created = before == nil
                touch(s, rel, created ? .create : .edit)
                guard !isBinary(rel) else { continue }
                let n = (editCount[key] ?? 0) + 1
                editCount[key] = n
                let after = created ? mockContents(rel, root: s.root)
                                    : mutate(before ?? "", rel: rel, n: n)
                store.seedDemoRevision(sessionId: s.sessionId, root: s.root, relPath: rel,
                                       ts: s.ts.addingTimeInterval(2), before: before ?? "",
                                       after: after, tool: s.tool, created: created,
                                       turnId: turnBySession[s.sessionId])
                current[key] = after

            default:
                continue
            }
        }
        store.finishDemoSeed()

        // Materialize the final state of every file into the mock tree.
        let fm = FileManager.default
        for (root, files) in filesByRoot {
            for rel in files {
                let dest = DemoMode.diskPath((root as NSString).appendingPathComponent(rel))
                // diskPath leaves anything outside the fictional home alone —
                // never write there.
                guard dest.hasPrefix(DemoMode.supportRoot.path) else { continue }
                try? fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent,
                                        withIntermediateDirectories: true)
                if isBinary(rel) {
                    let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D]
                    fm.createFile(atPath: dest, contents: Data(png))
                } else {
                    let text = current[root + "\u{1}" + rel] ?? mockContents(rel, root: root)
                    try? text.write(toFile: dest, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    private static func loadSteps(_ db: OpaquePointer?) -> [Step] {
        var out: [Step] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT e.session_id, s.working_dir, e.kind, e.tool_name, e.tool_input, e.timestamp, e.id
        FROM events e JOIN sessions s ON s.id = e.session_id
        WHERE e.kind IN ('userMessage', 'toolUse') ORDER BY e.timestamp ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        let home = DemoMode.displayHome + "/"
        while sqlite3_step(stmt) == SQLITE_ROW {
            func str(_ i: Int32) -> String {
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
            }
            let root = FileActivityStore.normalizedRoot(str(1))
            guard root.hasPrefix(home), let sid = UUID(uuidString: str(0)) else { continue }
            out.append(Step(sessionId: sid, root: root, kind: str(2), tool: str(3),
                            input: str(4), ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
                            eventId: str(6)))
        }
        return out
    }

    // MARK: - Path heuristics

    private static func isPathLike(_ s: String) -> Bool {
        !s.isEmpty && !s.contains(" ") && s.contains(".") && !s.hasPrefix("/") && !s.hasPrefix("..")
    }

    private static func isBinary(_ rel: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "ico", "woff", "woff2", "pdf"]
            .contains((rel as NSString).pathExtension.lowercased())
    }

    /// "new Date() in src/components" → "src/components".
    private static func grepDirectory(_ input: String) -> String? {
        for sep in [" in ", " across "] {
            if let r = input.range(of: sep, options: .backwards) {
                let dir = input[r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                if !dir.isEmpty, !dir.contains(" "), !dir.hasPrefix("..") {
                    // A file target ("…in src/render/theme.css") searches its folder.
                    return dir.contains(".") ? (dir as NSString).deletingLastPathComponent : dir
                }
            }
        }
        return nil
    }

    private static func scaffold(for files: Set<String>, root: String) -> Set<String> {
        let name = (root as NSString).lastPathComponent
        var out: Set<String> = ["README.md", ".github/workflows/ci.yml"]
        if files.contains(where: { $0.hasSuffix(".py") }) {
            out.formUnion(["pyproject.toml", "requirements.txt", "tests/conftest.py"])
        } else if files.contains(where: { $0.hasSuffix(".go") }) {
            out.formUnion(["go.mod", "Makefile", "cmd/\(name)/main.go"])
        } else {
            out.formUnion(["package.json", "tsconfig.json", "vitest.config.ts"])
        }
        return out
    }

    // MARK: - Mock contents

    private static func stem(_ rel: String) -> String {
        var s = ((rel as NSString).lastPathComponent as NSString).deletingPathExtension
        for suffix in [".module", ".test", ".stories"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return s
    }

    private static func pascal(_ s: String) -> String {
        let parts = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let joined = parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        guard let first = joined.first else { return "Module" }
        return first.isNumber ? "M" + joined : joined
    }

    private static func camel(_ s: String) -> String {
        let p = pascal(s)
        return p.prefix(1).lowercased() + p.dropFirst()
    }

    private static func mockContents(_ rel: String, root: String) -> String {
        let project = (root as NSString).lastPathComponent
        let ext = (rel as NSString).pathExtension.lowercased()
        let name = pascal(stem(rel))
        let fn = camel(stem(rel))

        if rel == "package.json" {
            return """
            {
              "name": "@meridian/\(project)",
              "private": true,
              "version": "0.14.2",
              "scripts": {
                "dev": "next dev",
                "build": "next build",
                "lint": "eslint . --max-warnings=0",
                "test": "vitest run"
              }
            }

            """
        }
        if rel == "README.md" {
            return """
            # \(project)

            Meridian & Vale internal project.

            ## Getting started

            ```sh
            pnpm install
            pnpm dev
            ```

            """
        }

        switch ext {
        case "tsx":
            return """
            import type { ReactNode } from 'react'

            type \(name)Props = {
              children?: ReactNode
              className?: string
            }

            export function \(name)({ children, className }: \(name)Props) {
              return (
                <div className={className} data-component="\(fn)">
                  {children}
                </div>
              )
            }

            """
        case "ts", "mjs", "js":
            return """
            export interface \(name)Options {
              verbose?: boolean
            }

            export async function \(fn)(options: \(name)Options = {}) {
              if (options.verbose) console.debug('[\(fn)] start')
              return { ok: true as const }
            }

            """
        case "css":
            return """
            .root {
              display: flex;
              gap: var(--space-2);
              color: var(--color-text);
            }

            .root:focus-visible {
              outline: 2px solid var(--color-focus);
            }

            """
        case "sql":
            if rel.hasPrefix("migrations/") {
                return """
                BEGIN;

                CREATE TABLE IF NOT EXISTS \(fn.lowercased()) (
                  id BIGSERIAL PRIMARY KEY,
                  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
                );

                COMMIT;

                """
            }
            return """
            SELECT
              campaign_id,
              date_trunc('day', occurred_at) AS day,
              count(*) AS events
            FROM events
            WHERE occurred_at >= now() - interval '90 days'
            GROUP BY 1, 2
            ORDER BY 2;

            """
        case "py":
            return """
            from __future__ import annotations

            import pandas as pd


            def \(fn.lowercased())(df: pd.DataFrame) -> pd.DataFrame:
                return df.copy()

            """
        case "go":
            let pkg = rel.hasPrefix("cmd/") ? "main"
                : ((rel as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if pkg == "main" {
                return """
                package main

                import "log"

                func main() {
                \tlog.Println("starting \(project)")
                }

                """
            }
            return """
            package \(pkg.isEmpty ? "main" : pkg)

            import "context"

            func \(name)(ctx context.Context) error {
            \t_ = ctx
            \treturn nil
            }

            """
        case "yaml", "yml":
            return """
            name: \(stem(rel))
            on:
              pull_request:
              push:
                branches: [main]

            """
        case "toml":
            return """
            [project]
            name = "\(project)"
            version = "0.9.0"
            requires-python = ">=3.12"

            """
        case "json":
            return """
            {
              "compilerOptions": {
                "strict": true,
                "target": "ES2022",
                "moduleResolution": "bundler"
              }
            }

            """
        default:
            return "\(rel)\n"
        }
    }

    /// One plausible agent edit: a new helper appended to the file.
    private static func mutate(_ text: String, rel: String, n: Int) -> String {
        let ext = (rel as NSString).pathExtension.lowercased()
        let fn = camel(stem(rel))
        let base = text.hasSuffix("\n") ? text : text + "\n"
        switch ext {
        case "ts", "tsx", "mjs", "js":
            return base + """

            export function \(fn)Guard\(n)(value: unknown): value is string {
              return typeof value === 'string' && value.length > 0
            }

            """
        case "css":
            return base + """

            .root[data-state='active-\(n)'] {
              background: var(--color-surface-raised);
            }

            """
        case "py":
            return base + """


            def validate_\(n)(df: pd.DataFrame) -> None:
                if df.empty:
                    raise ValueError("empty frame")

            """
        case "go":
            return base + """

            func validate\(n)(id string) bool {
            \treturn id != ""
            }

            """
        case "sql":
            return base + """

            -- rev \(n): exclude test campaigns
            -- WHERE campaign_id NOT IN (SELECT id FROM test_campaigns)

            """
        default:
            return base + "# revision \(n)\n"
        }
    }
}
