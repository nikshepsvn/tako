import Foundation

/// After a usage limit: waiting for the reset. Moving to another account is in
/// SessionStore+Accounts. The user picks either; Tako never does it for them.
extension SessionStore {
    /// A minute's grace: resets land on the minute, and the first request after one can still bounce.
    private static let resetGrace: TimeInterval = 60

    /// The reset to offer waiting for, when an agent stopped on a limit that has one.
    func rateLimitReset(for session: TerminalSession, now: Date = Date()) -> Date? {
        session.limitStop?.resetsAt.flatMap { $0 > now ? $0 : nil }
    }

    /// When the limit resets, tells the agent to carry on.
    func continueAtReset(_ session: TerminalSession) {
        guard let reset = rateLimitReset(for: session) else { return }
        session.resumeAt = reset
        persist()
        session.record(.note, "Will continue \(LimitStop.moment(reset))")
        armContinue(session)
    }

    func cancelContinue(_ session: TerminalSession) {
        session.resumeAt = nil
        persist()
    }

    /// Continues scheduled before Tako last quit. One whose reset passed meanwhile goes out as
    /// soon as the agent is back at its prompt.
    func rearmContinues() { sessions.forEach(rearmContinue) }

    /// For one that came back after the others, its old copy having outlived the last Tako.
    func rearmContinue(_ session: TerminalSession) {
        if session.resumeAt != nil { armContinue(session) }
    }

    private func armContinue(_ session: TerminalSession, retryIn: TimeInterval? = nil) {
        guard let reset = session.resumeAt else { return }
        // Wall time: the uptime clock stops while the Mac sleeps, which would push this past the reset.
        let delay = retryIn ?? max(0, reset.timeIntervalSinceNow + Self.resetGrace)
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay) { [weak self, weak session] in
            guard let self, let session, session.resumeAt == reset,
                  self.sessions.contains(where: { $0 === session }) else { return }
            self.continueNow(session)
        }
    }

    /// Sends the continue if the agent is still where it stopped, at an empty prompt. Any turn
    /// since cleared `resumeAt` (`forgetFailure`), so an agent that moved on, by the user or by
    /// Claude's own wait, is never told to go on.
    func continueNow(_ session: TerminalSession) {
        if case .exited = session.state {
            session.record(.failure, "Didn't continue after the reset: the agent had exited")
            session.unread = true
            return cancelContinue(session)
        }
        if session.isAsleep { wake(session) }
        // Not queued: a queued message would still go out after a turn the user starts first.
        guard session.atRest, !session.isWaking, session.showsAgentPrompt, session.inputIsEmpty else {
            return armContinue(session, retryIn: 10)
        }
        session.forgetFailure()
        _ = session.deliver("Your usage limit has reset. Continue where you left off.", from: nil)
    }
}
