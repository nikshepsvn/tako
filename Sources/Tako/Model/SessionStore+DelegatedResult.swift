import Foundation

/// The agent that started another with start_agent.
struct Delegator: Codable, Equatable {
    /// By session: the result still finds it after a rename or a restart of Tako.
    let session: UUID
    let label: String
    /// Its result went back; later turns are no longer the delegated task.
    var reported: Bool?
    /// How many agents stand between it and one nobody delegated to: 1 for a helper, 2 for a
    /// helper's helper. Nil in specs saved before it was counted, which is 1.
    var depth: Int?

    /// A cloud agent this deep starts no helpers of its own.
    static let deepest = 2
    static func depth(of spec: LaunchSpec) -> Int { spec.delegatedBy.map { $0.depth ?? 1 } ?? 0 }
}

/// A child's standing towards the parent it owes a result, in memory.
struct DelegatedReport {
    /// A result is being put together; the parent's waits on the child are answered with it.
    var isDue = false
    /// The last way the task stopped short that the parent was told of, so a child that keeps
    /// hitting the same limit says so once.
    var lastSetback: TurnResult.Status?
    /// Told that it finished while a background command of it still ran.
    var saidUnfinished = false
    /// The child's own last message to its parent, while it has done nothing since.
    private(set) var ownMessage: String?
    /// How often it finished on a message of its own. That may be the result or a question whose
    /// answer brings more work, so a few of these leave the task open.
    var ownEndings = 0
    /// The turn whose result closed the task.
    var finalTurn: Int?
    static let ownEndingsAllowed = 3

    mutating func messagedParent(_ id: String) { ownMessage = id }
    mutating func turnBegan() { ownMessage = nil }

    /// Work after the message means the message wasn't the result. Housekeeping isn't work.
    mutating func usedTool(_ name: String) {
        let housekeeping = ["set_status", "rename_terminal", "team_board", "send_message", "task_result"]
        if !housekeeping.contains(where: name.hasSuffix) { ownMessage = nil }
    }
}

/// Where a child's work is, read from Git off the main thread.
struct WorkFacts: Equatable {
    var branch: String?
    var folder: String?
    /// Changed since the branch was cut, uncommitted included; nil when that wasn't read.
    var files: [String]?
    /// On the project's cloud box: other agents get at it through GitHub.
    var isOnBox = false
    /// On a box: commits no remote has, and files not committed; nil when it couldn't be asked.
    var unpushed: Int?
    var uncommitted: Int?
    /// When `files` is cut short, how many there are.
    var fileCount: Int?

    static let listed = 30

    static func read(at path: String, base: String?) -> WorkFacts {
        guard FileManager.default.fileExists(atPath: path) else { return WorkFacts() }
        guard let branch = Review.currentBranch(at: path) else { return WorkFacts(folder: path) }
        return WorkFacts(branch: branch, folder: path, files: Review.fileDiffs(at: path, base: base).map(\.path))
    }

    var line: String {
        var parts: [String] = []
        if let branch { parts.append("Branch: \(branch)" + (isOnBox ? " (\(onGitHub))" : "")) }
        if let folder { parts.append("Folder: \(folder)") }
        if let files {
            let shown = files.prefix(Self.listed).joined(separator: ", ")
            let count = fileCount ?? files.count
            let more = count > Self.listed ? " and \(count - Self.listed) more" + (isOnBox ? "" : " (agent_changes lists them)") : ""
            parts.append(files.isEmpty ? "Changed files: none" : "Changed files (\(count)): \(shown)\(more)")
        }
        return parts.joined(separator: ". ")
    }

    /// What of a cloud agent's branch others can fetch.
    private var onGitHub: String {
        guard let unpushed else { return "on its cloud box; on GitHub only once it is pushed" }
        let left = [unpushed > 0 ? "\(unpushed) commit\(unpushed == 1 ? "" : "s") not pushed" : nil,
                    uncommitted.flatMap { $0 > 0 ? "\($0) file\($0 == 1 ? "" : "s") not committed" : nil }].compactMap { $0 }
        return left.isEmpty ? "all of it is on GitHub" : "only on its cloud box: " + left.joined(separator: ", ")
    }
}

/// A delegated task's result goes back to the agent that gave it, by itself and once. Before, the
/// child was asked to send a message when done; one that forgot, failed, hit a limit or exited left
/// its parent waiting for nothing.
extension SessionStore {
    /// A child between two turns looks finished: its result waits this long for another turn.
    static let resultSettleDelay: TimeInterval = 2
    /// An interrupted child is usually about to be told something else by the user.
    static let interruptedDelay: TimeInterval = 60
    /// The longest reply put in the message itself; a longer one goes to a file.
    static let inlineReplyLimit = 3000
    /// For a parent on a box, which can't open files on this Mac.
    static let boxReplyLimit = 7000

    /// The child's turn ended, or its last subagent did: reports it once it stays at rest.
    func delegatedTurnSettled(_ child: TerminalSession) {
        guard let result = child.turnLog.last, isWorthReporting(result.status, of: child), child.runningSubagents.isEmpty else { return }
        if case .exited = child.state { return }
        let interrupted = result.status == .interrupted
        // Not while interrupted: that long a hold would keep the parent's wait open for nothing. One
        // being moved to another account comes back idle, which isn't an answer to that wait.
        child.delegatedReport.isDue = !interrupted || child.stateSource == "move"
        DispatchQueue.main.asyncAfter(deadline: .now() + (interrupted ? Self.interruptedDelay : Self.resultSettleDelay)) { [weak self, weak child] in
            guard let self, let child else { return }
            self.delegatedResultDue(child, turn: result.number)
        }
    }

    /// The child's last turn ended otherwise than it said at first. When the parent already has it
    /// as the task's result the task is open again: it hears this, and what comes after.
    func delegatedTurnCorrected(_ child: TerminalSession) {
        // Not settled yet: it is reported once it is.
        guard child.turnLog.settling == nil else { return }
        if let final = child.delegatedReport.finalTurn, final == child.turnLog.last?.number {
            child.spec.delegatedBy?.reported = nil
            child.delegatedReport.finalTurn = nil
            child.delegatedReport.lastSetback = nil
            persist()
        }
        delegatedTurnSettled(child)
    }

    private func isWorthReporting(_ status: TurnResult.Status, of child: TerminalSession) -> Bool {
        guard let parent = child.spec.delegatedBy, parent.reported != true else { return false }
        return status == .finished || child.delegatedReport.lastSetback != status
    }

    /// Whether the child still rests on turn `turn`, with nothing on its way to it.
    private func restsOn(_ turn: Int, _ child: TerminalSession) -> Bool {
        guard sessions.contains(where: { $0 === child }), child.turnLog.last?.number == turn, !child.turnLog.running,
              child.turnLog.isQuiet, child.queue.isEmpty, child.runningSubagents.isEmpty else { return false }
        if case .exited = child.state { return false }
        return true
    }

    func delegatedResultDue(_ child: TerminalSession, turn: Int) {
        guard restsOn(turn, child), let result = child.turnLog.last, isWorthReporting(result.status, of: child) else {
            return delegatedReportOff(child)
        }
        let path = child.spec.workPath, base = child.spec.baseBranch, isCloud = child.spec.isCloud, spec = child.spec
        Task { @MainActor [weak self, weak child] in
            // A cloud agent's files are on its box, not at this path here.
            let facts: WorkFacts
            if isCloud {
                facts = await CloudSessions.active?.workFacts(for: spec) ?? WorkFacts(branch: spec.worktreeBranch, isOnBox: true)
            } else {
                facts = await Task.detached(priority: .userInitiated) { WorkFacts.read(at: path, base: base) }.value
            }
            guard let self, let child else { return }
            // The latest word on the turn: a limit can come to light while Git ran.
            guard self.restsOn(turn, child), let result = child.turnLog.last, self.isWorthReporting(result.status, of: child) else {
                return self.delegatedReportOff(child)
            }
            self.reportDelegated(child, result, facts: facts)
        }
    }

    /// Nothing to report after all: waits held for the report go by the child's state again.
    private func delegatedReportOff(_ child: TerminalSession) {
        guard child.delegatedReport.isDue, !child.turnLog.running else { return child.delegatedReport.isDue = false }
        child.delegatedReport.isDue = false
        agentToolsStateChanged(child)
    }

    /// The child exited or is being closed before its task was reported.
    func delegatedChildGone(_ child: TerminalSession, _ status: TurnResult.Status) {
        guard isWorthReporting(status, of: child) else { return }
        // Already told that it exited: closing its terminal adds nothing.
        if status == .closed, child.delegatedReport.lastSetback == .exited { return }
        let last = child.turnLog.last
        let result = TurnResult(number: last?.number ?? 0, status: status, reason: last?.status == status ? last?.reason : nil,
                                reply: child.lastReply, messages: [], endedAt: Date())
        // Without Git: the folder may be gone a moment from now, and closing doesn't wait.
        let facts = WorkFacts(branch: child.git?.branch ?? child.spec.worktreeBranch, folder: child.spec.isCloud ? nil : child.spec.workPath,
                              isOnBox: child.spec.isCloud)
        reportDelegated(child, result, facts: facts)
    }

    func reportDelegated(_ child: TerminalSession, _ result: TurnResult, facts: WorkFacts) {
        guard let parent = child.spec.delegatedBy else { return }
        let own = result.status == .finished ? result.report?.status : nil
        let stillRuns = result.status == .finished && own != .done && child.backgroundShells > 0 && !child.delegatedReport.saidUnfinished
        let toBox = sessions.first { $0.id == parent.session }?.spec.isCloud == true
        let text = Self.delegatedReportText(child, result, facts: facts, stillRuns: stillRuns, forBox: toBox)
        child.delegatedReport.isDue = false
        if result.status != .finished {
            child.delegatedReport.lastSetback = result.status
        } else if own == .blocked || own == .question {
            // It said the task isn't done: an answer brings more work, and that result comes too.
        } else if stillRuns {
            child.delegatedReport.saidUnfinished = true
        } else if own == nil, child.delegatedReport.ownMessage != nil, child.delegatedReport.ownEndings + 1 < DelegatedReport.ownEndingsAllowed {
            child.delegatedReport.ownEndings += 1
        } else {
            child.spec.delegatedBy?.reported = true
            child.delegatedReport.finalTurn = result.number
            persist()
        }
        let framed = agentMessagePrefix + "\(child.label) (\(child.kind.displayName), via Tako): " + singleLine(sanitizeMessage(text))
        if mayComeBack(parent.session) {
            return holdMessage(AgentMessage(text: framed, from: MessageSender(child)), for: parent.session, label: parent.label)
        }
        guard let session = sessions.first(where: { $0.id == parent.session }), session.id != child.id else {
            EventLog.record("message", session: child.label, "result not sent: @\(parent.label), which asked for it, has closed",
                            fields: ["to_session": parent.session.uuidString, "outcome": "target gone", "final": true])
            return
        }
        // A wait the parent holds on the child is the message. If its turn is over nobody reads
        // the wait's answer, so the message goes too.
        let answered = answerDelegatorWaits(on: child, by: session, text)
        if answered, session.turnLog.running { return }
        let delivery = session.post(framed, from: MessageSender(child))
        if !delivery.accepted { child.record(.note, "Its result didn't reach @\(session.label): \(delivery.reply)") }
    }

    /// Answers the parent's open waits for the child to be done. True when a reply went out with
    /// `text`. A wait still open for other agents only notes that this one is done: it may yet be
    /// cancelled, and the result would go with it.
    private func answerDelegatorWaits(on child: TerminalSession, by parent: TerminalSession, _ text: String) -> Bool {
        let waits = agentTools.waits.filter { $0.value.target == child.id && $0.value.caller == parent.id && $0.value.goal == .done }
        var answered = false
        for (id, wait) in waits {
            let replies = wait.group?.isOneShort ?? true
            finishWait(id, replies ? "@\(child.label): " + text : describeForWait(child) + " · its result comes as a message")
            answered = answered || replies
        }
        return answered
    }

    /// Whether `caller`'s wait on `child` is about to be answered with the child's result.
    func awaitsDelegatedReport(_ child: TerminalSession, for caller: UUID?) -> Bool {
        guard let caller, child.delegatedReport.isDue else { return false }
        return child.spec.delegatedBy?.session == caller
    }

    static func delegatedReportText(_ child: TerminalSession, _ result: TurnResult, facts: WorkFacts, stillRuns: Bool, forBox: Bool = false) -> String {
        let report = result.status == .finished ? result.report : nil
        var parts = ["the task you gave me: \(report?.status.rawValue ?? result.status.words)" + (result.reason.map { " (\($0))" } ?? "") + "."]
        if let report { parts.append(report.details) }
        if stillRuns { parts.append("A background command of mine is still running; if it leads to more work, that result comes too.") }
        if !facts.line.isEmpty { parts.append(facts.line + ".") }
        if let own = child.delegatedReport.ownMessage, result.status == .finished {
            parts.append("What I did is in my message \(own).")
        } else if let reply = result.reply, !reply.isEmpty {
            parts.append("Final reply: " + inlineOrFile(reply, name: "result-\(child.id.uuidString.prefix(8).lowercased())-\(result.number)",
                                                               forBox: forBox))
        } else if report == nil {
            parts.append("There was no final reply; read_terminal shows the screen.")
        }
        return parts.joined(separator: "\n")
    }

    /// `reply` whole, or its start and the file that has all of it.
    static func inlineOrFile(_ reply: String, name: String, forBox: Bool = false) -> String {
        guard reply.count > (forBox ? boxReplyLimit : inlineReplyLimit) else { return reply }
        if forBox { return String(reply.suffix(boxReplyLimit)) + "\n(The last \(boxReplyLimit) of \(reply.count) characters; read_terminal shows more.)" }
        guard let path = LongText.save(reply, name: name) else {
            return String(reply.prefix(inlineReplyLimit)) + "\n(The first \(inlineReplyLimit) of \(reply.count) characters; saving the rest to a file failed. read_terminal shows more.)"
        }
        return String(reply.prefix(1000)) + "\n(The first 1000 of \(reply.count) characters. All of it is in \(path))"
    }
}
