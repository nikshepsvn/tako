import Foundation

/// Agents are pinned to the account they started on. Moving one takes its conversation into the
/// other account's history and restarts it there, resuming where it was: the way out of a usage
/// limit without losing the thread. Only ever because the user picked the account.
extension SessionStore {
    /// What a moved agent is told, when a usage limit is what cut its last turn short.
    nonisolated static let continueAfterMove = "Your last turn stopped on a usage limit. Continue where you left off."

    /// The user picked another account for `session`. At rest it goes at once; mid-turn, or with
    /// work running under it, Tako first says what would stop.
    func requestMove(_ session: TerminalSession, to account: AgentAccount) {
        let running = Self.stoppedByMove(session)
        guard !running.isEmpty else { move(session, to: account); return }
        confirm("Move @\(session.label) to \(account.name) now?",
                "This stops \(running.joined(separator: " and ")). The conversation so far goes with it.") { [weak self, weak session] approved in
            guard approved, let self, let session else { return }
            self.move(session, to: account)
        }
    }

    /// What is running that a move would end, in words.
    static func stoppedByMove(_ session: TerminalSession) -> [String] {
        var running: [String] = []
        if session.state == .working || session.state.needsAttention { running.append("the turn it is on") }
        let helpers = session.runningSubagents.count
        if helpers > 0 { running.append("\(helpers) subagent\(helpers == 1 ? "" : "s")") }
        if session.backgroundShells > 0 { running.append("\(session.backgroundShells) background command\(session.backgroundShells == 1 ? "" : "s")") }
        return running
    }

    /// Ends the agent, copies its conversation, then starts it on `account`. If the copy fails it
    /// starts again where it was, and the user hears why. False when there is nothing to move.
    @discardableResult
    func move(_ session: TerminalSession, to account: AgentAccount) -> Bool {
        let accounts = AccountStore.shared
        let current = accounts.given(session.spec.account, kind: session.kind)
        guard session.kind.isAgent, account.kind == session.kind, current.id != account.id, !session.isMoving else { return false }
        // Every cloud agent runs on the box's one sign-in: a move would only change the card.
        guard !session.spec.isCloud else {
            report(UserFacingError(headline: "@\(session.label) wasn't moved.", detail: "Cloud agents all use the cloud box's sign-in."))
            return false
        }
        let carryOn = session.limitStop != nil
        keepChosenModes(session)
        let plan = MovePlan(session, from: current, to: account)
        session.endForMove {
            let result = plan.run()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self, weak session] in
                    guard let self, let session, self.sessions.contains(where: { $0 === session }) else { return }
                    self.finishMove(session, plan: plan, result: result, carryOn: carryOn)
                }
            }
        }
        return true
    }

    /// The model and mode it is on now, which may not be the ones it was launched with: the
    /// relaunch passes these, and would otherwise undo what the user changed since.
    private func keepChosenModes(_ session: TerminalSession) {
        guard session.kind == .claude, !session.isAsleep else { return }
        var options = session.spec.options ?? AgentOptions()
        if options.model != nil, let model = session.usage.modelID.flatMap(AgentOptions.validModel) { options.model = model }
        // The footer only, so words in the conversation don't count; and never up to full access,
        // which is for the user to give.
        let footer = session.surface.readViewport().split(separator: "\n").suffix(5).joined(separator: "\n")
        if options.mode != nil, let mode = PromptScreen.claudeMode(footer), mode != .fullAccess { options.mode = mode }
        if !options.isEmpty { session.spec.options = options }
    }

    private func finishMove(_ session: TerminalSession, plan: MovePlan, result: Result<MovePlan.Outcome, ConversationCopy.Failure>, carryOn: Bool) {
        switch result {
        case .success(let outcome):
            session.spec.account = plan.destination.id
            session.usage.limits = nil
            // The copied log ends with what the old account had used.
            usageOwners.startLogs(of: plan.destination)
            saveUsage()
            session.forgetFailure()
            session.record(.note, "Moved to the \(plan.destination.name) account" + (outcome.carried ? " with its whole conversation" : ""))
            session.record(.note, "Not carried: " + outcome.lost.joined(separator: ", "))
            persist()
            session.restart()
            // Queued: it goes out once the agent is at its prompt, past any trust or sign-in screen.
            if carryOn { _ = session.deliver(Self.continueAfterMove, from: nil) }
        case .failure(let failure):
            session.record(.failure, "Not moved to \(plan.destination.name). " + failure.explanation)
            session.restart()
            report(UserFacingError(headline: "@\(session.label) is still on \(plan.source.name).", detail: failure.explanation))
        }
    }

    /// Opens a terminal that signs an account in with the CLI's own login flow.
    func signIn(_ account: AgentAccount) {
        var spec = LaunchSpec(label: "\(account.kind.rawValue)-\(account.id)-login", kind: .shell,
                              cwd: NSHomeDirectory(), command: account.kind.adapter?.signInCommand)
        spec.labelSource = .auto
        spec.account = account.isDefault ? nil : account.id
        spec.accountKind = account.kind
        create(spec)
    }
}

/// Everything a move needs, read on the main thread before the agent ends; `run` does the copying
/// off it.
struct MovePlan: Sendable {
    struct Outcome: Equatable { var carried: Bool; var lost: [String] }

    let source: AgentAccount
    let destination: AgentAccount
    /// Its own conversation, then the one it was forked from, which is all there is before its
    /// first message.
    let conversations: [String]
    let cwds: [String]
    /// It has had a turn, so finding no conversation is a fault rather than nothing to carry.
    let hadTurn: Bool
    let takesMemory: Bool
    let takesServers: Bool

    @MainActor init(_ session: TerminalSession, from source: AgentAccount, to destination: AgentAccount) {
        self.source = source
        self.destination = destination
        conversations = [session.spec.agentSessionId, session.spec.forkOf].compactMap { $0 }.filter(isSafeIdentifier)
        cwds = [session.spec.workPath, expandTilde(session.spec.cwd)] + (session.git.map { [$0.mainRoot] } ?? [])
        hadTurn = session.timeline.contains { $0.kind == .prompt || $0.kind == .done }
            || (session.kind.adapter?.assignsSessionID == false && session.spec.agentSessionId != nil)
        takesMemory = AccountSharing.isOn(.memory, for: destination)
        takesServers = AccountSharing.isOn(.mcpServers, for: destination)
    }

    func run() -> Result<Outcome, ConversationCopy.Failure> { run(from: source.homeDirectory, to: destination.homeDirectory) }

    func run(from: URL, to: URL) -> Result<Outcome, ConversationCopy.Failure> {
        guard let adapter = source.kind.adapter else { return .failure(.notFound) }
        let items = conversations.lazy.map { adapter.conversationItems(id: $0, cwds: cwds, root: from) }.first { !$0.isEmpty }
        guard let items else { return hadTurn ? .failure(.notFound) : .success(Outcome(carried: false, lost: lost(memoryFailed: false))) }
        if case .failure(let failure) = ConversationCopy.copy(items, from: from, to: to) { return .failure(failure) }
        var memoryFailed = false
        if takesMemory {
            for item in Set(adapter.memoryItems(cwds: cwds)) {
                do { try ConversationCopy.copyMissing(item, from: from, to: to) } catch { memoryFailed = true }
            }
        }
        return .success(Outcome(carried: true, lost: lost(memoryFailed: memoryFailed)))
    }

    /// What stays behind, named so nobody finds out by missing it.
    private func lost(memoryFailed: Bool) -> [String] {
        var lost = ["background commands", "permissions allowed for that session only", "MCP servers you signed in to"]
        guard source.kind == .claude else { return lost }
        if memoryFailed { lost.append("some project memory (it couldn't be copied)") } else if !takesMemory { lost.append("project memory (off for this account)") }
        if !takesServers, !destination.isDefault { lost.append("your own MCP servers (off for this account)") }
        return lost
    }
}
