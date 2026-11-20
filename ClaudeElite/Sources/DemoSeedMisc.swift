import Foundation

/// Deterministic PRNG so a reseeded demo container produces the same charts
/// every time — a screenshot set stays reproducible run to run.
private struct DemoRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed | 1 }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Token profile for one model, used to synthesise believable billing rows.
private struct DemoModelShape {
    let id: String
    let input: ClosedRange<Int>
    let output: ClosedRange<Int>
    let cacheRead: ClosedRange<Int>
    let cacheWrite: ClosedRange<Int>
}

/// Where a synthesised usage row gets attributed.
private struct DemoUsageTarget {
    let sessionId: UUID
    let projectPath: String
    let createdAt: Date
}

/// One authored background task plus the log file it "wrote".
private struct DemoBGSpec {
    let title: String
    let detail: String
    let kind: String
    /// "" leaves the task running; otherwise a legacy status token.
    let outcome: String
    let exitCode: Int32?
    let logName: String
    let log: String
}

extension DemoSeedData {

    /// Seeds the secondary dashboard surfaces. Only ever called when
    /// `DemoMode.isActive`, at which point every store already points at the
    /// demo container.
    @MainActor
    static func seedMisc() {
        seedUsage()
        seedBackgroundTasks()
        seedAgentHub()

        // Skipped, deliberately:
        //
        // • WorktreeStore — every insert path (`createForTicket`, `createBlank`,
        //   `sync`) shells out to real `git worktree add` against a real repo on
        //   disk, and `exec` is private. There is no way to register a row for
        //   a directory that does not exist, so seeding it would mean either
        //   inventing an API or creating throwaway git repos on the user's disk.
        //
        // • MCPManager — `servers` is not persisted; `MCPPanel` calls
        //   `refresh()` in `.task`, which replaces the array with `claude mcp
        //   list` output the moment the pane appears. Anything written here is
        //   discarded before it can be photographed. The agency-flavoured
        //   connectors live in MCPHub (the Agent Hub pane) instead.
        //
        // • GuestStore — holds only in-flight "Get Agent" invocations; its one
        //   persisted field (`recentModelKeys`) goes to UserDefaults, which is
        //   NOT redirected by demo mode, so seeding it would leak into the real
        //   app's picker. The durable guest-agent records live in MCPHub.
        //
        // • ChangelogStore — `refresh()` fetches release notes over the network
        //   and overwrites `entries`; nothing to seed.
    }

    // MARK: - Usage analytics

    /// Thirty days of billing rows with a weekday-peak / weekend-dip cadence,
    /// several models mixed, and a lifetime total in the low hundreds — the
    /// shape a five-person team racks up in a month.
    @MainActor
    private static func seedUsage() {
        // Sessions were inserted over the seeder's own sqlite connection, so
        // pull them into the store before attributing spend to them.
        SessionStore.shared.loadSessions()

        let targets: [DemoUsageTarget] = {
            let rows = SessionStore.shared.sessions
            if !rows.isEmpty {
                return rows
                    .map { DemoUsageTarget(sessionId: $0.id,
                                           projectPath: $0.workingDir,
                                           createdAt: $0.createdAt) }
                    .sorted { $0.createdAt < $1.createdAt }
            }
            // Nothing seeded ahead of us — stand up plausible stand-ins so the
            // dashboards still have project attribution.
            let paths = [
                "/Users/avery/Work/halcyon-foods-web",
                "/Users/avery/Work/northwind-bank-portal",
                "/Users/avery/Work/ceres-athletic-campaign"
            ]
            return (0..<6).map { i in
                DemoUsageTarget(sessionId: UUID(),
                                projectPath: paths[i % paths.count],
                                createdAt: Date().addingTimeInterval(-86_400 * Double(29 - i * 4)))
            }
        }()
        guard let oldest = targets.first else { return }

        let shapes: [DemoModelShape] = [
            .init(id: "claude-opus-4-8",
                  input: 3_000...9_000, output: 900...3_400,
                  cacheRead: 40_000...180_000, cacheWrite: 6_000...26_000),
            .init(id: "claude-opus-4-7",
                  input: 2_500...7_500, output: 800...2_800,
                  cacheRead: 30_000...150_000, cacheWrite: 5_000...20_000),
            .init(id: "claude-sonnet-4-6",
                  input: 3_500...11_000, output: 1_100...4_000,
                  cacheRead: 60_000...240_000, cacheWrite: 8_000...30_000),
            .init(id: "claude-haiku-4-5-20251001",
                  input: 4_000...14_000, output: 1_200...4_500,
                  cacheRead: 80_000...300_000, cacheWrite: 10_000...36_000)
        ]
        // Weighted deck: Sonnet does the bulk, Opus does the hard turns,
        // Haiku picks up the cheap mechanical ones.
        let deck = [0, 0, 0, 0, 0, 1, 1, 2, 2, 2, 2, 2, 2, 2, 3, 3, 3]

        // Sun, Mon, Tue, Wed, Thu, Fri, Sat — midweek peaks, weekend trickle.
        let weekdayFactor: [Double] = [0.16, 0.88, 1.18, 1.22, 1.10, 0.82, 0.20]
        let baseTurns = 32.0

        var rng = DemoRNG(seed: 0x4D45_5249_4449_414E)   // "MERIDIAN"
        let hour = 3_600.0
        let day = 86_400.0
        let nowSec = Date().timeIntervalSince1970
        // UTC midnight, so the dashboard's daily bins line up with the days we
        // are shaping. Pure arithmetic — no calendar component can fail here.
        let todayStart = (nowSec / day).rounded(.down) * day
        let elapsedToday = nowSec - todayStart

        var batch: [UsageStore.Entry] = []

        for daysAgo in 0...29 {
            let dayStart = todayStart - day * Double(daysAgo)
            // 1970-01-01 was a Thursday; index 4 in a Sunday-first week.
            let dayIndex = Int((dayStart / day).rounded())
            let weekday = ((dayIndex + 4) % 7 + 7) % 7

            // Work happens between 15:00 and 23:30 UTC — i.e. a normal US
            // Pacific working day, and always inside one daily bin.
            var lo = 15.0 * hour
            var hi = 23.5 * hour
            var dayScale = 1.0
            if daysAgo == 0 {
                hi = min(hi, max(0, elapsedToday - 600))
                if hi <= lo {
                    lo = max(0, hi - 1.5 * hour)
                    dayScale = 0.25
                } else {
                    dayScale = max(0.2, (hi - lo) / (8.5 * hour))
                }
            }

            let jitter = Double.random(in: 0.82...1.18, using: &rng)
            let turns = Int((baseTurns * weekdayFactor[weekday] * jitter * dayScale).rounded())
            guard turns > 0 else { continue }

            for _ in 0..<turns {
                let ts = Date(timeIntervalSince1970: dayStart + Double.random(in: lo...hi, using: &rng))
                let shape = shapes[deck[Int.random(in: 0..<deck.count, using: &rng)]]

                let input = Int.random(in: shape.input, using: &rng)
                let output = Int.random(in: shape.output, using: &rng)
                let cacheRead = Int.random(in: shape.cacheRead, using: &rng)
                let cacheWrite = Int.random(in: shape.cacheWrite, using: &rng)

                let price = HistoricalImporter.priceFor(shape.id)
                let cost =
                    Double(input) * price.inPerM / 1_000_000 +
                    Double(output) * price.outPerM / 1_000_000 +
                    Double(cacheRead) * price.cacheReadPerM / 1_000_000 +
                    Double(cacheWrite) * price.cacheWritePerM / 1_000_000

                // Attribute to a session that already existed on that day.
                let eligible = targets.filter { $0.createdAt <= ts }
                let target = eligible.isEmpty
                    ? oldest
                    : eligible[Int.random(in: 0..<eligible.count, using: &rng)]

                batch.append(.init(
                    sessionId: target.sessionId,
                    timestamp: ts,
                    model: shape.id,
                    inputTokens: input,
                    outputTokens: output,
                    cacheReadTokens: cacheRead,
                    cacheWriteTokens: cacheWrite,
                    costUsd: cost,
                    projectPath: target.projectPath,
                    costIsExact: true
                ))
            }
        }

        UsageStore.shared.importBatch(batch)

        // The rate-limit card on the usage dashboard reads a live in-memory
        // store; without this it renders an empty gauge in every screenshot.
        RateLimitStore.shared.update(status: "allowed",
                                     utilization: 0.58,
                                     resetsAt: Date().addingTimeInterval(86_400 * 2.4))
    }

    // MARK: - Background tasks

    @MainActor
    private static func seedBackgroundTasks() {
        let sessionIds: [String] = {
            let rows = SessionStore.shared.sessions
            guard !rows.isEmpty else { return [UUID().uuidString.lowercased()] }
            return rows.map { $0.id.uuidString.lowercased() }
        }()

        let specs: [DemoBGSpec] = [
            .init(title: "Halcyon Foods — regenerate hero renders",
                  detail: "npm run build:assets -- --brand halcyon --preset hero-2x",
                  kind: "bash",
                  outcome: "done", exitCode: 0,
                  logName: "halcyon-hero-renders.log",
                  log: """
                  > meridian-assets@3.4.1 build:assets
                  > node scripts/render.mjs --brand halcyon --preset hero-2x

                  [render] loading brand tokens ........ halcyon-foods@2026.03
                  [render] hero/harvest-bowl ........... 2400x1350  1.9 MB
                  [render] hero/orchard-crate .......... 2400x1350  2.1 MB
                  [render] hero/pantry-flatlay ......... 2400x1350  1.7 MB
                  [render] hero/market-morning ......... 2400x1350  2.4 MB
                  [render] writing manifest ............ dist/hero/manifest.json
                  [render] 4 renders in 1m 52s
                  Done.
                  """),
            .init(title: "Northwind Bank — nightly Contentful export",
                  detail: "meridian-cli content export --space northwind --env production",
                  kind: "schedule",
                  outcome: "done", exitCode: 0,
                  logName: "northwind-contentful-export.log",
                  log: """
                  [00:15:02] export started  space=northwind env=production
                  [00:15:09] entries      1,842 fetched
                  [00:15:14] assets         617 fetched
                  [00:15:21] locales          3 (en-US, en-CA, fr-CA)
                  [00:15:33] wrote exports/northwind-2026-09-02.json (14.8 MB)
                  [00:15:34] uploaded to archive bucket
                  [00:15:34] export complete in 32s
                  """),
            .init(title: "Ceres Athletic — Lighthouse run on staging",
                  detail: "npx lighthouse https://staging.ceresathletic.com --preset=desktop --output=json",
                  kind: "bash",
                  outcome: "failed", exitCode: 1,
                  logName: "ceres-lighthouse.log",
                  log: """
                  Lighthouse 12.4.0
                  Connecting to staging.ceresathletic.com ...
                  Runtime error encountered: NO_FCP
                  The page did not paint any content. Please ensure you keep the
                  browser window in the foreground during the load and try again.

                    at Driver.<anonymous> (lighthouse-core/gather/driver.js:1104:21)

                  Note: staging returned 502 for /_next/static/chunks/main.js — the
                  preview deploy is still building. Re-run once the deploy settles.
                  """),
            .init(title: "Brand asset sync — Figma → DAM",
                  detail: "meridian-cli assets sync --source figma --project ceres-athletic-ss26",
                  kind: "download",
                  outcome: "", exitCode: nil,
                  logName: "figma-asset-sync.log",
                  log: """
                  [assets] resolving Figma file  Ceres SS26 — Master
                  [assets] 412 exportable frames found
                  [assets] downloading  128/412  (2x png + svg)
                  [assets]   ok  logo/ceres-mark-primary
                  [assets]   ok  logo/ceres-mark-reverse
                  [assets]   ok  campaign/ss26-billboard-a
                  [assets]   ok  campaign/ss26-billboard-b
                  [assets]   ok  social/ss26-story-01
                  [assets] queue depth 284, eta ~6m
                  """),
            .init(title: "Watch staging deploy — halcyon-foods-web",
                  detail: "meridian-cli deploy watch --app halcyon-foods-web --env staging",
                  kind: "monitor",
                  outcome: "", exitCode: nil,
                  logName: "halcyon-deploy-watch.log",
                  log: """
                  watching deploy dpl_7Q2K4  app=halcyon-foods-web env=staging
                  [build]   installing dependencies ......... done (48s)
                  [build]   next build ...................... running
                  [build]   compiled 214 routes
                  [build]   generating static pages 180/214
                  still building — polling every 15s
                  """),
            .init(title: "Copy audit — Northwind disclosures sweep",
                  detail: "meridian-cli copy audit --brand northwind --rules regulated-finance",
                  kind: "bash",
                  outcome: "done", exitCode: 0,
                  logName: "northwind-copy-audit.log",
                  log: """
                  [audit] rule pack: regulated-finance v9
                  [audit] scanned 264 copy decks across 3 campaigns
                  [audit] 11 findings
                    high  · savings-hub/hero.md:4      APY claim missing effective date
                    high  · savings-hub/hero.md:12     "guaranteed" needs legal review
                    med   · onboarding/step-2.md:31    disclosure below the fold
                    med   · rewards/tile-c.md:8        rate range not qualified
                    low   · 7 more style-guide nits
                  [audit] report → reports/northwind-copy-audit-2026-09-02.html
                  """),
            .init(title: "Regression suite — meridian-design-system",
                  detail: "pnpm test -- --runInBand --coverage",
                  kind: "bash",
                  outcome: "done", exitCode: 0,
                  logName: "design-system-tests.log",
                  log: """
                  PASS  packages/tokens/__tests__/palette.test.ts
                  PASS  packages/react/__tests__/Button.test.tsx
                  PASS  packages/react/__tests__/DataTable.test.tsx
                  PASS  packages/react/__tests__/Disclosure.test.tsx

                  Test Suites: 38 passed, 38 total
                  Tests:       604 passed, 604 total
                  Statements:  93.4%
                  Time:        2m 11s
                  """)
        ]

        let store = BackgroundTaskStore.shared
        for (i, spec) in specs.enumerated() {
            let path = writeDemoLog(named: spec.logName, contents: spec.log)
            let sid = sessionIds[i % sessionIds.count]
            let isLive = spec.outcome.isEmpty
            let tid = store.start(
                sessionId: sid,
                title: spec.title,
                detail: spec.detail,
                kind: spec.kind,
                // Live work gets a comfortable deadline so a demo left open on
                // screen doesn't turn red mid-screenshot.
                deadline: isLive ? Date().addingTimeInterval(90 * 60) : nil,
                harnessId: "bash_" + UUID().uuidString.prefix(8).lowercased(),
                outputPath: path
            )
            if let path, let bytes = fileSize(atPath: path) {
                store.noteProgress(id: tid, bytes: bytes)
            }
            if !isLive {
                store.finish(id: tid, status: spec.outcome, exitCode: spec.exitCode,
                             actor: "warden",
                             note: spec.outcome == "failed"
                                ? "process exited non-zero"
                                : "process exited cleanly")
            }
        }

        // One live task carries an explicit acknowledgement so the "acked"
        // affordance is visible in the pane.
        if let watch = store.tasks.first(where: { $0.kind == "monitor" && !$0.state.isTerminal }) {
            store.acknowledge(id: watch.id,
                              note: "Deploy is slow but healthy — holding until the build finishes.",
                              actor: "agent")
        }
    }

    /// Writes a background-task log into the demo container and returns its
    /// path, so the task detail view has a real output tail to render.
    @MainActor
    private static func writeDemoLog(named name: String, contents: String) -> String? {
        let dir = DemoMode.supportRoot.appendingPathComponent("bg-logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        do {
            try (contents + "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return url.path
    }

    private static func fileSize(atPath path: String) -> Int64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.size] as? NSNumber)?.int64Value
    }

    // MARK: - Agent Hub (MCP guests + telemetry)

    @MainActor
    private static func seedAgentHub() {
        let hub = MCPHub.shared

        // (guest, status) — connectors and outside agents that have joined
        // over ClaudeElite's MCP server.
        let roster: [(name: String, vendor: String, model: String, kind: String,
                      emoji: String, colorHex: String, caps: [String],
                      intro: String, client: String, status: String)] = [
            ("Contentful Bridge", "Contentful", "contentful-mcp-1.4", "Content Connector",
             "📄", "#2478CC",
             ["read_entries", "publish_entry", "list_assets", "diff_environments"],
             "I mirror the Halcyon and Northwind spaces into this workspace so copy decks can be read and published without leaving the thread.",
             "Claude Code", "active"),

            ("Figma Liaison", "Figma", "figma-mcp-0.9", "Design Connector",
             "🎨", "#A259FF",
             ["read_file", "export_frames", "list_components", "watch_library"],
             "Design-side connector for the Ceres SS26 master file and the shared Meridian component library.",
             "Claude Code", "working"),

            ("Snowflake Analyst", "Snowflake", "snowflake-mcp-2.1", "Data Connector",
             "❄️", "#29B5E8",
             ["run_query", "describe_table", "list_warehouses"],
             "Read-only warehouse access for campaign performance pulls. Scoped to the MEDIA_ANALYTICS database.",
             "Claude Code", "idle"),

            ("Slack Relay", "Slack", "slack-mcp-1.2", "Comms Connector",
             "💬", "#4A154B",
             ["post_message", "read_channel", "list_channels"],
             "Posts build results and copy-audit findings into #meridian-delivery and pulls client feedback threads back in.",
             "Claude Code", "active"),

            ("Atlas", "OpenAI", "gpt-5.2", "Reviewer",
             "🧭", "#10A37F",
             ["review_copy", "critique_layout", "summarise_thread"],
             "Second-opinion reviewer. I read the thread and push back on claims that legal will not sign off on.",
             "Cursor", "idle"),

            ("Pica", "Google", "gemini-3-pro", "Build Agent",
             "🛠", "#E07A5F",
             ["run_tests", "open_pull_request", "read_session"],
             "I pick up build and test chores from the backlog so the humans stay on the client work.",
             "Zed", "left")
        ]

        for g in roster {
            let guest = hub.introduceGuest(
                name: g.name, vendor: g.vendor, model: g.model, kind: g.kind,
                emoji: g.emoji, colorHex: g.colorHex, capabilities: g.caps,
                intro: g.intro, client: g.client)
            if g.status != "active" {
                hub.setStatus(guestId: guest.id, status: g.status)
            }
        }

        // Telemetry — a plausible recent action log, newest last so the
        // inserted order reads sensibly in the DB viewer.
        let actions: [(guest: String, method: String, tool: String, args: String,
                       ok: Bool, error: String, ms: Double, summary: String)] = [
            ("Contentful Bridge", "initialize", "", "{}", true, "", 41,
             "handshake accepted · protocol 2025-06-18"),
            ("Contentful Bridge", "tools/call", "list_sessions", "{\"limit\":20}", true, "", 63,
             "20 sessions returned"),
            ("Contentful Bridge", "tools/call", "read_session",
             "{\"sessionId\":\"halcyon-autumn-launch\"}", true, "", 118,
             "read 46 events from Halcyon autumn launch thread"),
            ("Figma Liaison", "tools/call", "search_sessions",
             "{\"query\":\"ceres billboard crop\"}", true, "", 88,
             "3 matching threads"),
            ("Figma Liaison", "tools/call", "post_message",
             "{\"text\":\"SS26 billboard exports are staged in the DAM\"}", true, "", 52,
             "message delivered to the Ceres Athletic thread"),
            ("Slack Relay", "tools/call", "post_message",
             "{\"channel\":\"#meridian-delivery\"}", true, "", 71,
             "posted copy-audit summary"),
            ("Snowflake Analyst", "tools/call", "run_query",
             "{\"sql\":\"select channel, spend from MEDIA_ANALYTICS.WEEKLY\"}", true, "", 1_940,
             "9 rows · weekly spend by channel"),
            ("Atlas", "tools/call", "list_tickets", "{\"status\":\"open\"}", true, "", 44,
             "14 open tickets"),
            ("Atlas", "tools/call", "create_ticket",
             "{\"title\":\"Northwind APY claim needs an effective date\"}", true, "", 97,
             "created MV-142"),
            ("Pica", "tools/call", "list_background_tasks", "{\"live\":true}", true, "", 29,
             "2 live tasks"),
            ("Pica", "tools/call", "run_tests", "{\"package\":\"meridian-design-system\"}",
             false, "workspace is locked by another agent", 210,
             "refused — concurrent test run in progress"),
            ("Slack Relay", "tools/call", "read_channel",
             "{\"channel\":\"#halcyon-client\",\"limit\":50}", true, "", 134,
             "50 messages · 4 unresolved client questions")
        ]

        for a in actions {
            let g = hub.guests.first { $0.name == a.guest }
            hub.log(method: a.method, tool: a.tool,
                    guestId: g?.id ?? "", guestName: a.guest,
                    client: g?.client ?? "Claude Code",
                    arguments: a.args, ok: a.ok, error: a.error,
                    durationMs: a.ms, summary: a.summary)
        }
    }
}
