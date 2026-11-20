import Foundation

/// Central configuration for "Context Sources" — external data (currently the
/// user's email across all their accounts) that ClaudeElite keeps fresh on disk
/// so any session's agent can search it with its own tools.
///
/// The emails are synced by `EmailSync` into two places:
///   1. `emails.sqlite` — a queryable index that powers the Context Sources UI.
///   2. `EmailContext/` — one markdown file per email, added to sessions via
///      `--add-dir` so the agent can Grep/Read them to "find the email I mean".
enum ContextSources {
    /// Whether synced email context is exposed to session agents (adds the
    /// email corpus dir + a system-prompt hint on every spawn). User-toggled.
    static var emailEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "contextSources.emailEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "contextSources.emailEnabled") }
    }

    /// How many of the newest emails per account to keep synced.
    static var perAccountLimit: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: "contextSources.perAccountLimit")
            return v == 0 ? 40 : v
        }
        set { UserDefaults.standard.set(newValue, forKey: "contextSources.perAccountLimit") }
    }

    static var supportDir: URL {
        let base = DemoMode.supportRoot
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var emailDbPath: String { supportDir.appendingPathComponent("emails.sqlite").path }

    /// Directory of per-email markdown files handed to agents via `--add-dir`.
    static var emailCorpusDir: URL {
        let dir = supportDir.appendingPathComponent("EmailContext", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// System-prompt line appended to sessions when email context is on, so the
    /// agent knows the corpus exists and how to reach it without being told.
    static var emailSystemPromptHint: String {
        """
        The user's recent emails across all their accounts are synced as markdown \
        files in the added directory `\(emailCorpusDir.path)` (one file per email, \
        newest first, filenames are `<date>_<account>_<subject>`). When the user \
        refers to an email — e.g. "the announcement about page ranking" — search \
        that directory yourself with Grep/Read to find and read the relevant \
        message. Do not ask which inbox; infer it from the content.
        """
    }
}
