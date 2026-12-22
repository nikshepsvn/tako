import Foundation

/// Something Sumi should hear about.
struct SumiEvent: Codable, Equatable {
    enum Kind: Codable, Equatable {
        case finished(String), failed(String), exited, steward(String)
        /// A session handed to Sumi is waiting, with the user's note for it.
        case needsYou(String, note: String?)
        /// Phone Mode: a wait Sumi was told of is still open after this long.
        case stillWaiting(String, seconds: Int)
        case stoppedHandling(String)
        /// The user turned Phone Mode on or off; not about one terminal.
        case phoneMode(Bool)
        /// The plan moved: tasks done, failed, started.
        case plan(String)
        /// A server exited with an error, with its last output.
        case serverCrashed(code: Int, tail: String)
        /// An agent Sumi follows has waited on the user for minutes.
        case waitingLong(String, minutes: Int)
        /// Tako approved a handled session's request as the user always does in that project.
        case autoApproved(String)
        /// What became of a message Sumi sent that had to wait in a queue.
        case messageReceipt(String)
        /// Its turn ended a while ago and a job it started in the background still runs.
        case onOwnJob(String, minutes: Int)
        /// Tako restarted: what came back, what didn't, and what was cut off.
        case restored(String)
    }

    var label: String
    var kind: Kind
    /// The note watch_terminal left for this terminal.
    var note: String?
    /// After a finish: the diff at the end of the turn, tests, files shared with another agent.
    var facts: [String] = []
    /// How long ago it happened, on one that was held back.
    var age: String?

    /// The same event with a finished reply cut to `limit` characters.
    func trimmed(to limit: Int) -> SumiEvent {
        guard case .finished(let reply) = kind, reply.count > limit else { return self }
        var copy = self
        copy.kind = .finished(FinalReply.excerpt(reply, limit: limit) ?? reply)
        return copy
    }

    var line: String { (age.map { "(\($0)) " } ?? "") + news }

    private var news: String {
        var line = "@\(label) "
        switch kind {
        case .needsYou(let reason, let note):
            return line + "is waiting: " + reason + (note.map { " (handle per: \($0))" } ?? "")
        case .stillWaiting(let reason, let seconds):
            return line + "is STILL waiting after \(seconds) s: " + reason
                + ". Push the user a notification now naming @\(label) and what it needs, then act on their answer."
        case .stoppedHandling(let why):
            return "stopped handling @\(label): " + why
        case .phoneMode(true):
            return "Phone Mode is on: the user is away and runs everything through you from their phone. Start with "
                + "list_terminals and give them a short roll call: one line per agent, @name, what it's doing. From now "
                + "on Tako tells you at once when any agent waits, fails or exits, and gathers finishes for up to a minute. Tako approves ordinary "
                + "permission requests itself; everything else comes to you. Relay each wait to the user at once, naming "
                + "the agent, and act on their answer with your tools (answer_prompt, choose_option, trust_folder, sign_in, "
                + "interrupt_agent, send_message). Approve a risky request only after they say yes to it."
        case .phoneMode(false):
            return "Phone Mode is off: the user is back at the Mac, and agents' waits go to them again."
        case .plan(let news):
            return "plan: " + news
        case .serverCrashed(let code, let tail):
            line += "(server) crashed with exit \(code)" + (tail.isEmpty ? "" : ": " + tail)
                + ". Tell its agent or restart_server it if the cause is clear"
        case .waitingLong(let reason, let minutes):
            line += "has waited \(minutes) min on the user: " + reason
                + ". They were notified; remind them, or unblock what depends on it"
        case .autoApproved(let key):
            line += "asked for \(key): approved, as the user always does in this project"
        case .finished(let summary):
            line += "finished: " + summary + (facts.isEmpty ? "" : " [" + facts.joined(separator: " · ") + "]")
        case .failed(let reason): line += "failed: " + reason
        case .exited: line += "exited"
        case .steward(let warning): line += "steward warning: " + warning
        case .messageReceipt(let receipt): return receipt
        case .onOwnJob(let job, let minutes):
            line += "isn't finished: its turn ended \(minutes) min ago, but a job it started in the background still runs: \(job). "
                + "You hear when it reports; read_terminal it if that is too long"
        case .restored(let what): return what
        }
        if let note { line += " (your note: \(note))" }
        return line
    }
}

/// Events gathered for up to a minute, so Sumi wakes once for all of them; what can't wait (a
/// question, a failure, a step Sumi asked to hear of) takes everything gathered along with it.
/// Kept across a restart until it is delivered. The message stays on one line: a typed newline
/// would submit it early.
struct SumiDigest: Codable, Equatable {
    /// How long an event may wait for others.
    enum Pace: Codable, Equatable {
        /// An agent waiting on the user, or a failure: barely gathered at all.
        case urgent
        /// Something Sumi waits for: a watched finish, a plan step, a message's fate.
        case soon
        /// News nobody waits for: an unwatched finish, a steward warning.
        case gather

        var window: TimeInterval {
            switch self {
            case .urgent: return SumiDigest.urgentWindow
            case .soon: return SumiDigest.soonWindow
            case .gather: return SumiDigest.window
            }
        }
    }

    struct Entry: Codable, Equatable {
        var event: SumiEvent
        var at: Date
        var pace: Pace
        /// Git is still reading this finish's diff; the event waits for it until `readBy`.
        var reading: UUID?
        var readBy: Date?

        func ready(at now: Date) -> Bool { reading == nil || pace == .urgent || readBy.map { $0 <= now } ?? true }
    }

    static let window: TimeInterval = 60
    static let soonWindow: TimeInterval = 1
    static let urgentWindow: TimeInterval = 0.3
    /// How soon a digest Sumi couldn't take yet is tried again.
    static let retryInterval: TimeInterval = 1
    /// How long a finish waits for the diff at the end of its turn.
    static let readingPatience: TimeInterval = 2
    /// An event told later than this says how old it is.
    static let ageShownAfter: TimeInterval = 120

    private(set) var entries: [Entry] = []
    /// Most events one digest carries: it is typed into Sumi as one message, and gathers for as
    /// long as Sumi is busy.
    static let cap = 50
    private var dropped = 0
    /// Sumi is starting a fresh conversation; the digest waits for it.
    var clearing = false
    /// The requests these events tell Sumi of; a yes from the user counts only after they went out.
    var asks: [String] = []

    private enum CodingKeys: String, CodingKey { case entries, dropped, asks }

    var events: [SumiEvent] { entries.map(\.event) }
    var isEmpty: Bool { entries.isEmpty }

    /// When the first of these events has waited long enough.
    var dueAt: Date? {
        entries.map { max($0.at.addingTimeInterval($0.pace.window), $0.ready(at: .distantPast) ? .distantPast : $0.readBy ?? .distantPast) }.min()
    }

    /// Kinds nobody waits for gather whatever the caller says; everything else goes out soon.
    static func pace(for kind: SumiEvent.Kind) -> Pace {
        switch kind {
        case .needsYou, .stillWaiting, .failed: return .urgent
        case .steward, .autoApproved: return .gather
        default: return .soon
        }
    }

    mutating func add(_ event: SumiEvent, urgent: Bool = false, pace: Pace? = nil, reading: UUID? = nil, at now: Date = Date()) {
        // The same news about the same agent twice says nothing new: keep the latest.
        entries.removeAll { $0.event.label == event.label && $0.event.line == event.line }
        entries.append(Entry(event: event, at: now, pace: urgent ? .urgent : pace ?? Self.pace(for: event.kind),
                             reading: reading, readBy: reading == nil ? nil : now.addingTimeInterval(Self.readingPatience)))
        // Over the cap, the news nobody waits for goes first, and an urgent event last.
        while entries.count > Self.cap {
            let index = entries.firstIndex { $0.pace == .gather } ?? entries.firstIndex { $0.pace == .soon } ?? 0
            entries.remove(at: index)
            dropped += 1
        }
    }

    /// Git answered for a finish: its diff goes first among the facts.
    mutating func settle(_ reading: UUID, fact: String?) {
        guard let index = entries.firstIndex(where: { $0.reading == reading }) else { return }
        entries[index].reading = nil
        if let fact { entries[index].event.facts.insert(fact, at: 0) }
    }

    func isDue(at now: Date) -> Bool {
        guard let dueAt else { return false }
        return now >= dueAt
    }

    /// The message for everything gathered so far. A finish whose diff is still being read stays
    /// for the next one; the rest of the digest starts over empty.
    mutating func take(cleared: String? = nil, at now: Date = Date()) -> String? {
        let ready = entries.filter { $0.ready(at: now) }
        guard !ready.isEmpty else { return nil }
        let older = dropped > 0 ? " (\(dropped) older updates left out; list_terminals for the current state)" : ""
        entries.removeAll { $0.ready(at: now) }
        asks = []
        dropped = 0
        return Self.message(ready.map { $0.told(at: now) }, cleared: cleared) + older
    }

    static func message(_ events: [SumiEvent], cleared: String? = nil) -> String {
        var text = "Tako: "
        if let cleared { text += cleared + " " }
        if events.count == 1 {
            text += events[0].line
        } else {
            // Many finishes in one digest share a budget, so the typed message stays bounded.
            let share = FinalReply.share(of: events.filter { if case .finished = $0.kind { return true } else { return false } }.count)
            text += "\(events.count) updates: " + events.enumerated().map { "[\($0 + 1)] \($1.trimmed(to: share).line)" }.joined(separator: " ")
        }
        return text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

private extension SumiDigest.Entry {
    /// The event as told now: one that waited says how long ago it happened, and a finish whose
    /// diff never came says so rather than leaving it out.
    func told(at now: Date) -> SumiEvent {
        var told = event
        if reading != nil { told.facts.insert("diff not read (git was slow)", at: 0) }
        let age = now.timeIntervalSince(at)
        if age > SumiDigest.ageShownAfter { told.age = SessionStore.duration(age) + " ago" }
        return told
    }
}
