import Foundation

/// How one turn of an agent ended.
struct TurnResult: Equatable {
    enum Status: String {
        case finished, failed
        /// Stopped by a usage limit or a billing block.
        case limited
        /// Ended without the agent saying it was done (the user pressed Esc, or it was relaunched).
        case interrupted
        case exited, closed

        var words: String {
            switch self {
            case .finished: return "finished"
            case .failed: return "failed"
            case .limited: return "stopped by a limit"
            case .interrupted: return "interrupted"
            case .exited: return "exited"
            case .closed: return "closed by the user"
            }
        }
    }

    /// 1 for the session's first turn since Tako opened it.
    let number: Int
    var status: Status
    /// Why, for a turn that failed or hit a limit.
    var reason: String?
    /// The agent's whole closing message.
    var reply: String?
    /// The messages this turn answers, by id ("m12"); `TurnTracker.launchTask` for the first task.
    var messages: [String]
    var endedAt: Date
    /// What the agent itself said of its task in this turn, with task_result.
    var report: TaskReport?
}

/// Which turn answers which message. "Idle" alone can't tell: right after a message is handed
/// over the agent is still idle from the turn before, and a wait for "done" used to be answered
/// with that turn's result.
struct TurnTracker {
    static let launchTask = "task"
    static let kept = 10

    /// Handed to the agent; no turn has started on them yet.
    private(set) var owed: [String] = []
    private(set) var running = false
    private(set) var number = 0
    /// What the running turn answers.
    private(set) var taken: [String] = []
    /// Given to the running turn after it began. The agent reads them during the turn, or as a
    /// turn of their own right after it: `settling` waits to see which.
    private(set) var midTurn: [String] = []
    /// Ended, but not settled: another turn may follow by itself, or the agent's word may come.
    private(set) var settling: TurnResult?
    private(set) var results: [TurnResult] = []
    /// The last message that never started a turn, until one starts.
    private(set) var neverStarted: String?
    /// What the hook that ends the turn said about it.
    var ending: (status: TurnResult.Status, reason: String?)?
    /// What the agent said of its task in the running turn.
    var report: TaskReport?

    /// Nothing is on its way to the agent and its last turn's result stands.
    var isQuiet: Bool { owed.isEmpty && settling == nil }
    var last: TurnResult? { results.last }

    /// What the agent said of its task in the turn that is running or ended last; nil when it said
    /// nothing in that turn. Right as soon as the turn ends, also before its result stands.
    var taskReport: TaskReport? {
        if running { return report }
        return report ?? (settling ?? last)?.report
    }

    mutating func owe(_ id: String) {
        if running { midTurn.append(id) } else { owed.append(id) }
    }

    /// `id` won't reach the agent after all.
    mutating func forgive(_ id: String) {
        owed.removeAll { $0 == id }
        midTurn.removeAll { $0 == id }
    }

    mutating func giveUp(on id: String) {
        forgive(id)
        neverStarted = id
    }

    mutating func began() {
        guard !running else { return }
        if let settling { keep(settling) }
        settling = nil
        running = true
        number += 1
        taken = midTurn + owed
        midTurn = []
        owed = []
        neverStarted = nil
        ending = nil
        report = nil
    }

    /// The turn ended. `confirmed` when the agent itself said so. Returns whether the result
    /// stands already; otherwise `settle` closes it a moment later.
    mutating func ended(_ status: TurnResult.Status, reason: String?, reply: String?, confirmed: Bool, at now: Date = Date()) -> Bool {
        // Read before `began`, which clears it: the hook that ends an unseen turn is all there is.
        let said = ending, reported = report
        if !running { began() }
        running = false
        settling = TurnResult(number: number, status: said?.status ?? status, reason: said?.reason ?? reason,
                              reply: reply, messages: taken, endedAt: now, report: reported)
        taken = []
        ending = nil
        report = nil
        return confirmed && midTurn.isEmpty
    }

    /// The agent's own word for a turn already seen to end some other way.
    mutating func confirm(_ status: TurnResult.Status, reason: String?, reply: String?) {
        settling?.status = ending?.status ?? status
        settling?.reason = ending?.reason ?? reason
        settling?.reply = reply
        if let report { settling?.report = report }
        ending = nil
        report = nil
    }

    /// No other turn followed: messages given mid-turn were read during it.
    mutating func settle() -> TurnResult? {
        guard var result = settling else { return nil }
        result.messages += midTurn
        midTurn = []
        settling = nil
        keep(result)
        return result
    }

    /// How the last turn really ended, which its hook didn't say. False when none ended lately.
    @discardableResult
    mutating func correctLast(_ status: TurnResult.Status, reason: String, within: TimeInterval = 60, now: Date = Date()) -> Bool {
        if settling != nil {
            settling?.status = status
            settling?.reason = reason
            return true
        }
        guard let last = results.indices.last, now.timeIntervalSince(results[last].endedAt) < within else { return false }
        results[last].status = status
        results[last].reason = reason
        return true
    }

    func result(for message: String) -> TurnResult? { results.last { $0.messages.contains(message) } }

    /// Whether `message` still has no result: on its way, or in the turn that is running.
    func isOpen(_ message: String) -> Bool {
        (owed + midTurn + taken).contains(message) || settling?.messages.contains(message) == true
    }

    private mutating func keep(_ result: TurnResult) {
        results.append(result)
        if results.count > Self.kept { results.removeFirst(results.count - Self.kept) }
    }
}

/// Feeds the trackers from session states and hooks.
///
/// To follow a message to its result: keep the `id` of the `Delivery` that `TerminalSession.post`
/// returned, then read `turnResult(for:in:)` whenever `onTurnSettled` fires for that session.
extension SessionStore {
    /// How long a turn that ended without the agent's word, or with messages given to it midway,
    /// may still be followed by another before its result stands.
    static let turnSettleWindow: TimeInterval = 3
    /// How long a message may go without starting a turn before nobody waits for one.
    static let turnStartWindow: TimeInterval = 180

    /// What came of the turn that answered `message`; nil while it is on its way or being worked on.
    func turnResult(for message: String, in session: TerminalSession) -> TurnResult? {
        session.turnLog.result(for: message)
    }

    /// `message` was handed to the agent: a turn is owed for it.
    func oweTurn(_ session: TerminalSession, for message: String) {
        guard session.kind.isAgent else { return }
        session.turnLog.owe(message)
        watchForStart(of: message, in: session)
    }

    private func watchForStart(of message: String, in session: TerminalSession) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.turnStartWindow) { [weak self, weak session] in
            guard let self, let session else { return }
            self.turnStartDue(message, in: session)
        }
    }

    func turnStartDue(_ message: String, in session: TerminalSession) {
        guard session.turnLog.owed.contains(message) else { return }
        switch session.state {
        case .idle, .failed:
            session.turnLog.giveUp(on: message)
            agentToolsStateChanged(session)
        case .exited:
            session.turnLog.forgive(message)
        default:
            // Still starting, or stopped at a prompt: the turn may yet come.
            watchForStart(of: message, in: session)
        }
    }

    /// Every state change passes through here before anything reads `turns`.
    func turnStateChanged(_ session: TerminalSession) {
        guard session.kind.isAgent else { return }
        switch session.state {
        case .working where !session.turnLog.running:
            session.turnLog.began()
            session.lastReply = nil
            session.delegatedReport.turnBegan()
        case .needsInput(let reason):
            // A permission prompt can be a turn's first sign; a startup screen comes before any.
            if !session.turnLog.owed.isEmpty, !TerminalSession.isUsersOwn(reason) { session.turnLog.began() }
        case .idle where session.turnLog.running:
            let confirmed = Self.reportsTurnEnd(session.stateSource)
            endTurn(session, confirmed ? .finished : .interrupted, confirmed: confirmed)
        case .failed(let reason) where session.turnLog.running || !session.turnLog.owed.isEmpty:
            endTurn(session, .failed, reason: reason, confirmed: true)
        case .exited(let code) where session.turnLog.running || !session.turnLog.owed.isEmpty:
            endTurn(session, .exited, reason: code == 0 ? nil : "exit code \(code)", confirmed: true)
        case .starting where session.stateSource == "restart" || session.stateSource == "move":
            // A move restarts it too, but its state is already "starting" by then.
            let reason = session.stateSource == "move"
                ? "it was stopped to move it to another account; when it goes on, that result comes too" : "it was restarted"
            if session.turnLog.running { endTurn(session, .interrupted, reason: reason, confirmed: true) }
            let owed = session.turnLog.owed
            owed.forEach { session.turnLog.forgive($0) }
        default:
            break
        }
        if case .exited = session.state {
            messagesOrphaned(by: session)
            delegatedChildGone(session, .exited)
        }
    }

    /// The agent's own word ends a turn for sure; the registry, a keypress or a process poll only
    /// shows that it stopped.
    private static func reportsTurnEnd(_ source: String) -> Bool {
        !["claude registry", "approval", "process", "keyboard", "trust answered", "wake", "cloud screen"].contains(source)
    }

    private func endTurn(_ session: TerminalSession, _ status: TurnResult.Status, reason: String? = nil, confirmed: Bool) {
        let stands = session.turnLog.ended(status, reason: reason, reply: session.lastReply, confirmed: confirmed)
        guard !stands else { return settleTurn(session) }
        let number = session.turnLog.number
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.turnSettleWindow) { [weak self, weak session] in
            guard let self, let session, session.turnLog.settling?.number == number else { return }
            self.settleTurn(session)
            self.agentToolsStateChanged(session)
        }
    }

    private func settleTurn(_ session: TerminalSession) {
        guard let result = session.turnLog.settle() else { return }
        onTurnSettled.forEach { $0(session, result) }
        delegatedTurnSettled(session)
    }

    /// Stop or StopFailure from an agent Tako didn't see working: a turn a channel event started and
    /// that used no tools, one the registry already showed as over, or one from before a restart.
    func turnStoppedUnseen(_ session: TerminalSession) {
        var reason: String?
        if case .failed(let why) = session.state { reason = why }
        let status: TurnResult.Status = reason == nil ? .finished : .failed
        if session.turnLog.settling?.status == .interrupted {
            session.turnLog.confirm(status, reason: reason, reply: session.lastReply)
            // Messages given midway may still get their own turn: the timer closes it.
            if session.turnLog.midTurn.isEmpty { settleTurn(session) }
        } else {
            endTurn(session, status, reason: reason, confirmed: true)
        }
        agentToolsStateChanged(session)
    }

    /// What a hook that ends a turn says about how, before the state changes.
    func noteTurnEnding(_ session: TerminalSession, event: String, error: String?) {
        switch event {
        case "StopFailure":
            session.turnLog.ending = (["rate_limit", "billing_error"].contains(error ?? "") ? .limited : .failed, nil)
        case "Interrupt":
            session.turnLog.ending = (.interrupted, nil)
        default:
            session.turnLog.ending = nil
        }
    }
}
