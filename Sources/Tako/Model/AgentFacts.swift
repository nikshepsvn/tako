import Foundation

/// What Tako knows of one agent's last prompt, report and edit, each with its time, so nothing
/// it tells Sumi can pass an old report off as the current work's. Kept across a restart.
struct AgentFacts: Codable, Equatable {
    struct Said: Codable, Equatable {
        var text: String
        var at: Date
    }

    /// What began the current turn, or the last one.
    var prompt: Said?
    /// The closing message of the last turn that ended; empty text when it ended without one.
    var report: Said?
    /// The last file it edited with its own tools.
    var editedAt: Date?

    /// Everything on the timeline passes here, so the facts outlast its 300 entries.
    mutating func note(_ kind: TimelineEvent.Kind, _ text: String, at now: Date = Date()) {
        switch kind {
        case .prompt: prompt = Said(text: text, at: now)
        case .done: report = Said(text: text, at: now)
        case .edit: editedAt = now
        default: break
        }
    }

    /// The last report is about earlier work: something was asked of the agent since.
    var reportIsOld: Bool {
        guard let report, let prompt else { return false }
        return prompt.at > report.at
    }
}

extension SessionStore {
    /// What the agent was last asked and when, for standup.
    func promptNote(_ session: TerminalSession, now: Date) -> String? {
        session.facts.prompt.map { "asked \(Self.duration(now.timeIntervalSince($0.at))) ago: " + Self.clip($0.text, 120) }
    }

    /// The agent's last closing message with its age, and whether newer work has begun since.
    func reportNote(_ session: TerminalSession, now: Date) -> String? {
        guard let report = session.facts.report else {
            // Saved by a Tako that kept no times: all that is known is that it is from before.
            return Self.ownSummary(session).map { "last report, from before Tako restarted: " + Self.clip($0, 160) }
        }
        let old = session.facts.reportIsOld || (session.state == .working && session.stateChangedAt > report.at)
        let age = Self.duration(now.timeIntervalSince(report.at)) + " ago" + (old ? ", before the current work" : "")
        return report.text.isEmpty ? "last turn ended without a message \(age)" : "last report \(age): " + Self.clip(report.text, 160)
    }

    /// The card's summary when it is something the agent said, not an echo of its prompt.
    static func ownSummary(_ session: TerminalSession) -> String? {
        session.summary.flatMap { $0.isEmpty || $0.hasPrefix("› ") || $0.hasPrefix("<") ? nil : $0 }
    }

    /// How long it has been in its state. Coming back after a restart isn't a change of state worth
    /// counting from, so an agent at rest since says when it last did something instead.
    func stateAge(_ session: TerminalSession, now: Date) -> String {
        let latest = [session.facts.prompt?.at, session.facts.report?.at].compactMap { $0 }.max()
        guard session.state == .idle, let latest, latest < session.createdAt else {
            return Self.duration(now.timeIntervalSince(session.stateChangedAt))
        }
        return "(last active \(Self.duration(now.timeIntervalSince(latest))) ago)"
    }

    /// The last test run with its age, and whether files were edited since.
    func testNote(_ session: TerminalSession, now: Date) -> String? {
        guard let tests = session.testEvidence else { return nil }
        let edited = session.facts.editedAt.map { $0 > tests.date } ?? false
        return "tests " + (tests.passed ? "pass" : "FAIL") + " \(Self.duration(now.timeIntervalSince(tests.date))) ago"
            + (edited ? ", then edited" : "")
    }

    /// One line in events.jsonl per finished turn, so a briefing still counts them after a restart.
    func logFinish(_ session: TerminalSession, from previous: AgentState) {
        guard session.kind.isAgent, !session.isSumi, previous == .working, session.state == .idle,
              session.runningSubagents.isEmpty else { return }
        EventLog.record("turn", session: session.label, Self.clip(session.facts.report?.text ?? "", 160))
    }
}

/// The git numbers standup and finish reports carry, read when asked for and never waited on for long.
enum WorkReading {
    /// How long a standup waits for the slowest workspace.
    static let patience: TimeInterval = 3
}

/// Collects readings from several threads until time is up; late ones are dropped.
final class ReadingBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Value] = [:]

    func set(_ id: UUID, _ value: Value) { lock.lock(); values[id] = value; lock.unlock() }
    var all: [UUID: Value] { lock.lock(); defer { lock.unlock() }; return values }
}
