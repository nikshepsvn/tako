import Foundation

/// What Sumi is in the middle of, saved as it changes (`organizer-desk.json`) so a restart of Tako
/// forgets none of it. Every field is optional: an older or newer Tako's file still loads.
struct SumiDesk: Codable, Equatable {
    /// One agent's part, by session id.
    struct Seat: Codable, Equatable {
        /// watch_terminal's note, and the one that re-arms.
        var watch: String?
        var repeatWatch: String?
        /// Its waits are handed to Sumi.
        var delegation: Delegation?
        var facts: AgentFacts?
        /// It was mid-turn, so that turn was cut off.
        var working: Bool?

        /// Sumi waits on this agent for something.
        var isHeld: Bool { watch != nil || repeatWatch != nil || delegation.map { $0.scope != .phoneMode } ?? false }
        var isEmpty: Bool { self == Seat() }
    }

    var seats: [String: Seat]?
    var phoneModeSince: Date?
    var undelivered: SumiDigest?
}

/// When the user wrote to Sumi, for "what happened since I left".
struct UserWords: Codable, Equatable {
    /// Words closer together than this belong to one visit.
    static let visitGap: TimeInterval = 30 * 60

    private(set) var last: Date?
    /// The last words of the visit before this one.
    private(set) var before: Date?
    /// When Sumi last called standup, as Tako kept it before it kept the user's words.
    private(set) var at: Date?
    /// The last thing they said, and what Sumi answered, for the message after a clear.
    private(set) var said: String?
    private(set) var answer: String?

    init(at: Date? = nil) { self.at = at }

    mutating func spoke(_ text: String? = nil, at now: Date) {
        if let last, now.timeIntervalSince(last) > Self.visitGap { before = last }
        last = now
        if let text { said = String(text.prefix(300)); answer = nil }
    }

    mutating func answered(_ text: String) { answer = String(text.prefix(600)) }

    /// When the user left: their last words, or, when they are here again, the last ones before
    /// this visit. The prompt that asks "what happened?" would otherwise start the window at itself.
    func lastLeft(now: Date) -> Date? {
        guard let last else { return at }
        return now.timeIntervalSince(last) > Self.visitGap ? last : before ?? at
    }
}

extension SessionStore {
    // MARK: - Saving

    /// Something Sumi holds changed: saved in a moment, together with whatever else changes by then.
    func deskChanged() {
        guard sumiBrain.keepsDesk, !deskSaveScheduled else { return }
        deskSaveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.deskSaveScheduled = false
            self.saveDesk()
        }
    }

    /// `waiting`: until it is on disk (Tako is quitting).
    func saveDesk(waiting: Bool = false) {
        guard sumiBrain.keepsDesk else { return }
        sumiBrain.saveDesk(currentDesk(), waiting: waiting)
    }

    func currentDesk() -> SumiDesk {
        // Agents still on their way back keep the seat they had.
        var seats = sumiBrain.returning?.seats ?? [:]
        for session in sessions where session.kind.isAgent && !session.isSumi && !session.isChromeHelper {
            let seat = SumiDesk.Seat(watch: sumiWatches[session.id], repeatWatch: sumiBrain.repeatWatches[session.id],
                                     delegation: session.delegation, facts: session.facts == AgentFacts() ? nil : session.facts,
                                     working: session.state == .working ? true : nil)
            seats[session.id.uuidString] = seat.isEmpty ? nil : seat
        }
        return SumiDesk(seats: seats, phoneModeSince: phoneModeSince, undelivered: sumiDigest.isEmpty ? nil : sumiDigest)
    }

    // MARK: - After a restart

    /// Sessions come back one by one; Sumi is told once none has for this long.
    static let deskSettlesAfter: TimeInterval = 5

    /// A saved session is back: its watch, handover and dated facts with it. Phone Mode and the
    /// events Sumi hadn't heard come back with the first one.
    func returnToDesk(_ session: TerminalSession, now: Date = Date()) {
        guard var desk = sumiBrain.returning else { return }
        let first = sumiBrain.back == nil
        var back = sumiBrain.back ?? SumiReturn()
        if first {
            if let since = desk.phoneModeSince, phoneModeSince == nil {
                phoneModeSince = since
                phoneModeCameBack = true
                back.phoneModeSince = since
            }
            if let undelivered = desk.undelivered { sumiDigest = undelivered }
        }
        if let seat = desk.seats?.removeValue(forKey: session.id.uuidString) {
            session.facts = seat.facts ?? AgentFacts()
            sumiWatches[session.id] = seat.watch
            sumiBrain.repeatWatches[session.id] = seat.repeatWatch
            session.delegation = seat.delegation
            if seat.watch != nil || seat.repeatWatch != nil { back.watched.append(session.label) }
            if let delegation = seat.delegation, delegation.scope != .phoneMode { back.handled.append(session.label) }
            if seat.working == true, seat.isHeld || isPhoneModeOn || planRuns(on: session) { back.cutOff.append(session.label) }
        }
        sumiBrain.returning = desk
        sumiBrain.back = back
        back.count += 1
        sumiBrain.back = back
        let count = back.count
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.deskSettlesAfter) { [weak self] in
            guard let self, self.sumiBrain.back?.count == count else { return }
            self.settleDeskOnceAllAreBack()
        }
    }

    /// Terminals come back one at a time, and a slow one can take longer than the quiet spell.
    private func settleDeskOnceAllAreBack() {
        guard restoration.isUnderWay else { return settleDesk() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.deskSettlesAfter) { [weak self] in self?.settleDeskOnceAllAreBack() }
    }

    /// Everyone who was coming back is: Sumi hears once what was restored and what was lost.
    func settleDesk(now: Date = Date()) {
        guard var back = sumiBrain.back else { return }
        // One still held back (its old copy is running) keeps its seat until it returns.
        let later = (sumiBrain.returning?.seats ?? [:]).filter { id, _ in UUID(uuidString: id).map { restoration.waiting[$0] != nil } ?? false }
        back.lost = (sumiBrain.returning?.seats ?? [:]).filter { $0.value.isHeld && later[$0.key] == nil }.count
        back.plan = settlePlan()
        back.undelivered = sumiDigest.entries.count
        sumiBrain.returning = later.isEmpty ? nil : SumiDesk(seats: later)
        sumiBrain.back = nil
        if back.phoneModeSince != nil, isPhoneModeOn { resumePhoneMode() }
        if let note = back.note(now: now), sumi != nil || isPhoneModeOn {
            EventLog.record("restore", note)
            addToSumiDigest(SumiEvent(label: "tako", kind: .restored(note)))
        } else if !sumiDigest.isEmpty {
            scheduleSumiDigest()
        }
        deskChanged()
    }

    /// Phone Mode as it was before the restart: Sumi reachable from the phone again, agents'
    /// waits going to it, and a notification on the Mac for a user who is back.
    private func resumePhoneMode() {
        syncSumiFocusForPhone()
        for session in sessions { adoptIntoPhoneMode(session) }
        if let sumi { sumi.openRemoteControl() } else { remoteControlWhenSumiUp = true; startSumi() }
        guard let sumi = sumi ?? sessions.first else { return }
        notifier.post(session: sumi, title: "Phone Mode is still on",
                      body: "It was on when Tako restarted, so agents' requests still go to Sumi. Turn it off at the top of the sidebar.",
                      foreground: true, kind: .needsYou)
    }

    // MARK: - The user's words

    /// The user pressed Return on text of their own in Sumi's terminal.
    func userTypedToSumi(now: Date = Date()) {
        sumiConsent.userTyped(at: now)
        sumiBrain.userWords.spoke(at: now)
    }
}

/// What came back after a restart, gathered while sessions return.
struct SumiReturn: Equatable {
    var count = 0
    var watched: [String] = []
    var handled: [String] = []
    /// Agents Sumi waits on whose turn the restart cut off.
    var cutOff: [String] = []
    var lost = 0
    var undelivered = 0
    var plan: [String] = []
    var phoneModeSince: Date?

    /// The one note Sumi gets; nil when it held nothing, so a plain restart doesn't wake it.
    func note(now: Date) -> String? {
        func list(_ labels: [String]) -> String { labels.map { "@" + $0 }.joined(separator: ", ") }
        var parts: [String] = []
        if let phoneModeSince { parts.append("Phone Mode is still on (since \(Briefing.stamp(phoneModeSince, now: now)))") }
        if !watched.isEmpty { parts.append("you still watch \(list(watched))") }
        if !handled.isEmpty { parts.append("you still handle \(list(handled))") }
        if !cutOff.isEmpty { parts.append("the restart cut off the current turn of \(list(cutOff)): they wait at their prompt, so send_message them to continue if the work still matters") }
        if lost > 0 { parts.append("\(lost) agent\(lost == 1 ? "" : "s") you watched or handled did not come back") }
        parts += plan
        if undelivered > 0 { parts.append("\(undelivered) update\(undelivered == 1 ? "" : "s") from before the restart \(undelivered == 1 ? "is" : "are") in this message, with their age") }
        return parts.isEmpty ? nil : "Tako restarted. " + parts.joined(separator: "; ")
    }
}
