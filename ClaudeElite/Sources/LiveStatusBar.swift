import SwiftUI

/// Always-visible activity strip below the message scroll while claude is
/// processing. Keeps the UI from ever looking frozen during long tool chains.
struct LiveStatusBar: View {
    @Bindable var session: ClaudeSession
    @State private var dots = 0
    @State private var elapsed: TimeInterval = 0
    @State private var startedAt = Date()

    private var activity: (icon: String, label: String) {
        // Latest unpaired tool use → show its name.
        // We walk backwards; the first toolUse encountered before any
        // matching toolResult is the one currently running.
        var paired = Set<String>()
        for e in session.events.reversed() {
            if e.kind == .toolResult, let tid = e.toolUseId {
                paired.insert(tid)
            } else if e.kind == .toolUse, let tid = e.toolUseId, !paired.contains(tid) {
                let name = e.toolName ?? "tool"
                return ("wrench.and.screwdriver.fill", "running \(name)")
            }
            // Stop walking at the last user message — earlier events are old turns.
            if e.kind == .userMessage { break }
        }
        if !session.partialAssistantText.isEmpty {
            return ("text.cursor", "writing…")
        }
        if session.isThinking {
            return ("brain", "thinking…")
        }
        return ("hourglass", "working…")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: activity.icon)
                .font(.system(size: 11))
                .foregroundColor(Theme.claudeOrange)
            Text(activity.label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.claudeOrange)
            // Animated dots
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(Theme.claudeOrange)
                        .frame(width: 4, height: 4)
                        .opacity(dots == i ? 1 : 0.3)
                }
            }
            Spacer()
            if elapsed >= 1 {
                Text(formatElapsed(elapsed))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
            if session.contextUtilization > 0 {
                Text("· ctx \(Int(session.contextUtilization * 100))%")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.dimText)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Theme.claudeOrange.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.claudeOrange.opacity(0.3)).frame(height: 1)
        }
        .onAppear {
            startedAt = Date()
            elapsed = 0
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 350_000_000)
                dots = (dots + 1) % 3
                elapsed = Date().timeIntervalSince(startedAt)
            }
        }
    }

    private func formatElapsed(_ t: TimeInterval) -> String {
        let s = Int(t)
        if s < 60 { return "\(s)s" }
        let m = s / 60
        let r = s % 60
        return "\(m)m\(String(format: "%02d", r))s"
    }
}
