import Foundation

/// When Sumi starts a new conversation. Every wake-up reads the whole conversation again, so a
/// long one is what Sumi costs; but a clear in the middle of a talk with the user loses its thread.
extension SessionStore {
    /// A conversation this long is replaced before the next digest, whatever the model's window.
    static let sumiClearTokens = 120_000
    /// Used only when the CLI doesn't report its window's size.
    static let sumiClearPercent: Double = 60
    /// The user has been quiet for this long.
    static let sumiQuietBeforeClear: TimeInterval = 10 * 60

    func sumiShouldStartOver(_ sumi: TerminalSession, now: Date = Date()) -> Bool {
        if let spoke = sumiBrain.userWords.last, now.timeIntervalSince(spoke) < Self.sumiQuietBeforeClear { return false }
        if let tokens = sumi.usage.contextTokens { return tokens >= Self.sumiClearTokens }
        return sumi.usage.contextPercent ?? 0 >= Self.sumiClearPercent
    }

    /// What a cleared Sumi starts with: where its memory is, its last exchange with the user, and
    /// the agents still waiting on an answer.
    func sumiCarryOver() -> String {
        var text = "Context was cleared: call standup, plan and recall to pick up; open threads are in \(ControlPaths.sumiNotes)."
        if let said = sumiBrain.userWords.said {
            text += " The user last wrote: \"\(said)\"."
            if let answer = sumiBrain.userWords.answer { text += " You answered: \"\(answer)\"." }
        }
        let open = sessions.compactMap { session -> String? in
            guard session.kind.isAgent, !session.isSumi, session.delegation != nil, case .needsInput(let reason) = session.state else { return nil }
            return "@\(session.label): " + Self.clip(waitDescription(session, reason: reason), 200)
        }
        if !open.isEmpty { text += " Still waiting on you or the user: " + open.joined(separator: "; ") + "." }
        return text
    }

    /// The user's turn with Sumi ended: its answer is kept for `sumiCarryOver`.
    func sumiAnsweredUser(_ sumi: TerminalSession) {
        guard sumi.userPrompt != nil, let reply = sumi.lastReply else { return }
        sumiBrain.userWords.answered(reply)
    }
}
