import Foundation

/// Plain-data contract for Demo Mode's seeded content.
///
/// Everything here is inert description — no persistence, no store access.
/// `DemoSeeder` is the only thing that turns these values into rows and files,
/// and it only ever writes into the demo container.
enum DemoContent {

    /// A fake working directory + its sessions. Rendered into ProjectStore,
    /// SessionStore and the sidebar.
    struct Project {
        let name: String
        /// Hex like "#E07A5F" — drives the sidebar project chip.
        let colorHex: String
        /// Absolute-looking path. Never has to exist on disk.
        let path: String
        let sessions: [Session]
    }

    struct Session {
        let title: String
        /// How long ago the session started, in days (fractional allowed).
        let daysAgo: Double
        let turns: [Turn]
    }

    /// One user message and the assistant reply it produced, plus any tool
    /// calls that happened in between.
    struct Turn {
        let user: String
        let assistant: String
        var tools: [ToolCall] = []
        /// Approximate cost of the turn in USD, for the usage dashboards.
        var costUsd: Double = 0
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var model: String = "claude-opus-5-5"
    }

    struct ToolCall {
        let name: String
        let input: String
        var output: String = ""
    }

    struct Ticket {
        let kind: String        // "bug" | "feature" | "chore" | "idea"
        let title: String
        let description: String
        let status: String      // "open" | "in_progress" | "closed"
        let priority: String    // "low" | "med" | "high" | "urgent"
        let createdDaysAgo: Double
        /// Which `Project.name` this ticket belongs to.
        let projectName: String
    }

    /// A file to write under the demo Claude home (`DemoMode.claudeHome`).
    /// `relativePath` is like "skills/brand-audit/SKILL.md".
    struct HomeFile {
        let relativePath: String
        let contents: String
    }
}

/// Namespaces the authored content. Each `DemoSeed*.swift` file extends this.
enum DemoSeedData {}
