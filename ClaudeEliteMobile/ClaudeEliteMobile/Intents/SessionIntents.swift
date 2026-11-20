import Foundation
import AppIntents

// MARK: - Start a session

/// "Hey Siri, start a session in my coin-listings project." Siri resolves the
/// project, asks for a first message, creates the session on the Mac, then
/// opens the app directly in that session's transcript.
struct StartSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Start a Session"
    static var description = IntentDescription(
        "Start a new Claude session in a project and send a first message.",
        categoryName: "Sessions")
    static var openAppWhenRun = true

    @Parameter(title: "Project")
    var project: ProjectEntity

    @Parameter(title: "Message", requestValueDialog: "What should I tell Claude to start with?")
    var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("Start a session in \(\.$project) and say \(\.$message)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let resp = try await IntentLink.shared.startSession(projectId: project.id, prompt: message)
        let thread = ThreadSummary(id: resp.sessionId, title: nil,
                                   workingDir: resp.workingDir,
                                   updatedAt: Date().timeIntervalSince1970,
                                   totalCost: 0, projectId: project.id)
        IntentRouter.shared.openSession(thread: thread)
        return .result(dialog: "Started a session in \(project.name) and sent your message.")
    }
}

// MARK: - Start a session in a brand-new project

/// "Hey Siri, start a new ClaudeElite project." Siri asks for a name (and a
/// first message), then the Mac actually creates the folder on disk, registers
/// it as a project, and starts a session in it.
struct StartNewProjectSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Start a New Project"
    static var description = IntentDescription(
        "Create a new project folder on your Mac and start a session in it.",
        categoryName: "Sessions")
    static var openAppWhenRun = true

    @Parameter(title: "Project Name", requestValueDialog: "What should I name the new project?")
    var name: String

    @Parameter(title: "Message", requestValueDialog: "What should I tell Claude to start with?")
    var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("Start a new project called \(\.$name) and say \(\.$message)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = try await IntentLink.shared.createProjectSession(name: name, prompt: message)
        let thread = ThreadSummary(id: result.sessionId, title: result.projectName,
                                   workingDir: result.workingDir,
                                   updatedAt: Date().timeIntervalSince1970,
                                   totalCost: 0, projectId: result.projectId)
        IntentRouter.shared.openSession(thread: thread)
        let projectName = result.projectName ?? name
        if result.created == false {
            return .result(dialog: "That project already existed, so I started a session in \(projectName).")
        }
        return .result(dialog: "Created a new project called \(projectName) and started a session.")
    }
}

// MARK: - Ask the active session

/// "Hey Siri, tell ClaudeElite to add a dark mode toggle." Sends a message into
/// whatever session is currently the voice target — no app launch, fully
/// hands-free. Queues behind Claude if it's mid-turn (default) unless you say
/// to interrupt.
struct AskClaudeIntent: AppIntent {
    static var title: LocalizedStringResource = "Send a Message to Claude"
    static var description = IntentDescription(
        "Send a message to the session you're currently working in.",
        categoryName: "Sessions")
    static var openAppWhenRun = false

    @Parameter(title: "Message", requestValueDialog: "What do you want to tell Claude?")
    var message: String

    @Parameter(title: "Interrupt if busy", default: false)
    var interrupt: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Tell Claude \(\.$message)") {
            \.$interrupt
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let out = try await IntentLink.shared.sendToActive(text: message, interrupt: interrupt)
        let where_ = out.folder.map { " in \($0)" } ?? ""
        switch out.status {
        case "queued":
            let pos = out.queuePosition.map { " (position \($0))" } ?? ""
            return .result(dialog: "Claude is busy, so I queued your message\(where_)\(pos).")
        case "interrupted":
            return .result(dialog: "I stopped Claude and sent your message\(where_).")
        default:
            return .result(dialog: "Sent your message\(where_).")
        }
    }
}

// MARK: - Send to a specific session

struct SendToSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Send a Message to a Session"
    static var description = IntentDescription(
        "Send a message into a specific session you pick.",
        categoryName: "Sessions")
    static var openAppWhenRun = false

    @Parameter(title: "Session")
    var session: SessionEntity

    @Parameter(title: "Message", requestValueDialog: "What's the message?")
    var message: String

    @Parameter(title: "Interrupt if busy", default: false)
    var interrupt: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$message) to \(\.$session)") {
            \.$interrupt
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = try await IntentLink.shared.sendToSession(id: session.id, text: message, interrupt: interrupt)
        if result.didQueue {
            return .result(dialog: "Queued your message for \(session.title).")
        }
        return .result(dialog: "Sent your message to \(session.title).")
    }
}

// MARK: - Session status

/// "Hey Siri, is my coin-listings session done?" Speaks whether the active
/// session is still working or has finished.
struct SessionStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Check Session Status"
    static var description = IntentDescription(
        "Ask whether Claude is still working or has finished.",
        categoryName: "Sessions")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let active = try await IntentLink.shared.activeSession()
        guard active.active, active.sessionId != nil else { throw IntentError.noActiveSession }
        let name = active.folderLabel ?? "your session"
        if active.streaming == true {
            return .result(dialog: "Claude is still working in \(name).")
        }
        return .result(dialog: "Claude has finished in \(name).")
    }
}

// MARK: - Read the latest reply

/// "Hey Siri, what did Claude say?" Reads out the most recent assistant reply
/// from the active session — great for driving / hands-free.
struct ReadLatestReplyIntent: AppIntent {
    static var title: LocalizedStringResource = "Read Claude's Last Reply"
    static var description = IntentDescription(
        "Read out Claude's most recent reply in the active session.",
        categoryName: "Sessions")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let active = try await IntentLink.shared.activeSession()
        guard let sid = active.sessionId, !sid.isEmpty else { throw IntentError.noActiveSession }
        let reply = try await IntentLink.shared.latestReply(sessionId: sid)
        let spoken = reply.count > 900 ? String(reply.prefix(900)) + "…" : reply
        return .result(value: reply, dialog: "\(spoken)")
    }
}

// MARK: - Open a session

/// "Hey Siri, open my coin-listings session." Focuses the session on the Mac
/// and opens its transcript on the phone.
struct OpenSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "Open a Session"
    static var description = IntentDescription(
        "Open a session on your iPhone and focus it on the Mac.",
        categoryName: "Sessions")
    static var openAppWhenRun = true

    @Parameter(title: "Session")
    var session: SessionEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$session)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await IntentLink.shared.focusSession(id: session.id)
        let thread = ThreadSummary(id: session.id, title: session.title,
                                   workingDir: session.folder,
                                   updatedAt: Date().timeIntervalSince1970,
                                   totalCost: nil, projectId: nil)
        IntentRouter.shared.openSession(thread: thread)
        return .result()
    }
}
