import SwiftUI
import Foundation

/// Lightweight @Observable wrapper over UserDefaults for app-wide toggles
/// that don't belong in per-session config.
@Observable
final class AppPrefs {
    static let shared = AppPrefs()

    var quickRepliesEnabled: Bool {
        didSet { UserDefaults.standard.set(quickRepliesEnabled, forKey: "quickRepliesEnabled") }
    }

    var quickRepliesHaikuFallback: Bool {
        didSet { UserDefaults.standard.set(quickRepliesHaikuFallback, forKey: "quickRepliesHaikuFallback") }
    }

    /// Sidebar filter — group sessions by project/directory.
    var groupSessionsByProject: Bool {
        didSet { UserDefaults.standard.set(groupSessionsByProject, forKey: "groupSessionsByProject") }
    }

    /// Sidebar sort order for sessions within a group.
    /// "recency" (last-touched, default) | "last_reply" (last assistant reply)
    /// | "started" (most recent first message) | "started_oldest" | "name"
    var sessionSortMode: String {
        didSet { UserDefaults.standard.set(sessionSortMode, forKey: "sessionSortMode") }
    }

    /// Sidebar sort order for projects (groups themselves).
    /// "manual" | "recency" | "name" | "count"
    var projectSortMode: String {
        didSet { UserDefaults.standard.set(projectSortMode, forKey: "projectSortMode") }
    }

    /// When true, hide projects that currently contain zero sessions.
    var hideEmptyProjects: Bool {
        didSet { UserDefaults.standard.set(hideEmptyProjects, forKey: "hideEmptyProjects") }
    }

    /// When true, sessions with an unsent draft float to the top of the
    /// sidebar (within their project group, and in flat mode globally).
    var draftsFirstInSidebar: Bool {
        didSet { UserDefaults.standard.set(draftsFirstInSidebar, forKey: "draftsFirstInSidebar") }
    }

    /// When true, hide every session that doesn't have an unsent draft —
    /// turns the sidebar into a "drafts only" view so the user can find
    /// the chats they've been composing in without scrolling past everything.
    var onlySessionsWithDrafts: Bool {
        didSet { UserDefaults.standard.set(onlySessionsWithDrafts, forKey: "onlySessionsWithDrafts") }
    }

    /// When true, a session whose claude CLI dies on a signal (exit 143 / 137)
    /// automatically replays its original prompt into a fresh session with the
    /// same agent. Off = the error bubble's Restart button only.
    var autoRestartOnCrash: Bool {
        didSet { UserDefaults.standard.set(autoRestartOnCrash, forKey: "autoRestartOnCrash") }
    }

    private init() {
        let d = UserDefaults.standard
        // Default both on; first-run reads the absent key as false, so seed.
        if d.object(forKey: "quickRepliesEnabled") == nil { d.set(true, forKey: "quickRepliesEnabled") }
        if d.object(forKey: "quickRepliesHaikuFallback") == nil { d.set(true, forKey: "quickRepliesHaikuFallback") }
        if d.object(forKey: "groupSessionsByProject") == nil { d.set(true, forKey: "groupSessionsByProject") }
        if d.object(forKey: "sessionSortMode") == nil { d.set("recency", forKey: "sessionSortMode") }
        if d.object(forKey: "projectSortMode") == nil { d.set("recency", forKey: "projectSortMode") }
        if d.object(forKey: "hideEmptyProjects") == nil { d.set(false, forKey: "hideEmptyProjects") }
        if d.object(forKey: "draftsFirstInSidebar") == nil { d.set(false, forKey: "draftsFirstInSidebar") }
        if d.object(forKey: "onlySessionsWithDrafts") == nil { d.set(false, forKey: "onlySessionsWithDrafts") }
        if d.object(forKey: "autoRestartOnCrash") == nil { d.set(true, forKey: "autoRestartOnCrash") }
        self.quickRepliesEnabled = d.bool(forKey: "quickRepliesEnabled")
        self.quickRepliesHaikuFallback = d.bool(forKey: "quickRepliesHaikuFallback")
        self.groupSessionsByProject = d.bool(forKey: "groupSessionsByProject")
        self.sessionSortMode = d.string(forKey: "sessionSortMode") ?? "recency"
        self.projectSortMode = d.string(forKey: "projectSortMode") ?? "recency"
        self.hideEmptyProjects = d.bool(forKey: "hideEmptyProjects")
        self.draftsFirstInSidebar = d.bool(forKey: "draftsFirstInSidebar")
        self.onlySessionsWithDrafts = d.bool(forKey: "onlySessionsWithDrafts")
        self.autoRestartOnCrash = d.bool(forKey: "autoRestartOnCrash")
    }
}
