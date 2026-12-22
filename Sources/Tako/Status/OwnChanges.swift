import Foundation

/// Whether a turn's changes are the agent's own. In a checkout several agents and the user share,
/// a dirty working tree says nothing about who changed it, and offering "Review" on an agent that
/// only answered a question sends the user to somebody else's work.
enum OwnChanges {
    struct Turn {
        /// The agent works in a worktree of its own: every change there is its.
        var ownFolder: Bool
        /// An edit tool ran.
        var edited: Bool
        /// Started by another agent's message, which takes no checkpoint. Such an agent reports
        /// its edits by hook; what a shell command wrote in that turn isn't seen.
        var fromMessage: Bool
        var checkpointed: Bool
    }

    /// Reads the turn's checkpoints when nothing cheaper settles it. Off the main thread.
    static func happened(in turn: Turn, at path: String, session: String) -> Bool {
        if turn.ownFolder || turn.edited { return true }
        if turn.fromMessage { return false }
        // With no record of the turn there is no telling, so the user decides.
        guard turn.checkpointed, let last = Checkpoints.turns(at: path, session: session).last else { return true }
        return !Checkpoints.touched(at: path, session: session, from: last.index).isEmpty
    }
}

extension TerminalSession {
    /// A new reading of what the agent's folder holds. `changed`: this turn's work is part of it.
    func takeDiff(_ stat: DiffStat?, changed: Bool, turnEnded: Bool) {
        // Set only when it differs: each of these redraws the agent's row.
        if diffStat != stat { diffStat = stat }
        if changed { hasUnreviewedWork = true }
        // Nil is a folder that couldn't be read, which says nothing about what is left to review.
        guard let stat else { return }
        if stat.isEmpty {
            // Committed elsewhere or undone: a later change by someone else isn't this agent's.
            hasUnreviewedWork = false
            if readyForReview { readyForReview = false }
        } else if turnEnded, hasUnreviewedWork, state == .idle {
            // What an earlier turn changed still wants a review after one that changed nothing.
            if !readyForReview { readyForReview = true }
        }
    }
}
