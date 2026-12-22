import Foundation

/// What stopped an agent: which of its account's usage limits, and when that one resets. Read from
/// the event that stopped it, never guessed from the meters alone: with a weekly limit reached, the
/// 5-hour window's reset is no use to anyone.
struct LimitStop: Equatable {
    enum Scope: Equatable {
        /// The short window (Claude's session limit, Codex's primary window).
        case session
        case weekly
        /// One model's own limit; another model may still have room.
        case model(String)
        /// Credits or a spend cap, which no window resets.
        case spend
        case unknown
    }

    var scope: Scope
    /// Nil when nothing said: Tako shows "reset time unknown" rather than a guess.
    var resetsAt: Date?
    /// The CLI's own sentence, shown when it says more than Tako could read out of it.
    var words: String?
    var at = Date()

    var title: String {
        switch scope {
        case .session: return "Session limit reached"
        case .weekly: return "Weekly limit reached"
        case .model(let name): return "\(name) limit reached"
        case .spend: return "Spend limit reached"
        case .unknown: return "Usage limit reached"
        }
    }

    /// "Weekly limit reached · resets Fri, Dec 25 at 11:30 PM".
    func text(now: Date = Date()) -> String {
        if let resetsAt {
            return resetsAt > now ? "\(title) · resets \(Self.when(resetsAt, now: now))" : "\(title) · it has reset since"
        }
        // The CLI's words may hold a reset Tako has no date for ("resets Mon 12:00am").
        if let words, words.lowercased().contains("reset") { return words }
        return scope == .spend ? title : "\(title) · reset time unknown"
    }

    /// A time today, a date and time otherwise: most resets are days away, where a bare
    /// "11:30 PM" reads as tonight.
    static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }

    /// The same after "continue": "at 3:45 PM", "Fri, Dec 25 at 11:30 PM".
    static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        (calendar.isDate(date, inSameDayAs: now) ? "at " : "") + when(date, now: now, calendar: calendar)
    }

    // MARK: - Claude

    /// Claude's StopFailure for a plan limit, from the best source that has it: the limit record
    /// in the transcript, then the sentence Claude showed, then the account's meters. Nil when it
    /// wasn't a plan limit ("temporarily limiting requests" is the server being busy).
    static func claude(record: [String: Any]?, message: String?, limits: RateLimits?, now: Date = Date()) -> LimitStop? {
        let named = message.flatMap(scope(inMessage:))
        if let record, let type = record["rateLimitType"] as? String {
            let reset = (record["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) }
            // The sentence names the model ("Opus limit"); the type only says the window.
            return LimitStop(scope: named ?? scope(ofType: type), resetsAt: reset, words: message, at: now)
        }
        if let message, !message.isEmpty, named == nil { return nil }
        guard let named else { return reached(limits, now: now) ?? LimitStop(scope: .unknown, at: now) }
        return LimitStop(scope: named, resetsAt: limits?.reset(of: named, now: now), words: message, at: now)
    }

    /// The window a meter says is full. With both full, the later reset is the one that counts.
    static func reached(_ limits: RateLimits?, now: Date = Date()) -> LimitStop? {
        guard let limits else { return nil }
        let week = (limits.sevenDayPercent ?? 0) >= 100 && (limits.sevenDayResets.map { $0 > now } ?? true)
        let short = (limits.fiveHourPercent ?? 0) >= 100 && (limits.fiveHourResets.map { $0 > now } ?? true)
        if week { return LimitStop(scope: .weekly, resetsAt: limits.sevenDayResets, at: now) }
        return short ? LimitStop(scope: .session, resetsAt: limits.fiveHourResets, at: now) : nil
    }

    /// "You've hit your weekly limit · resets …" → weekly; "… your Opus limit" → that model.
    static func scope(inMessage message: String) -> Scope? {
        // "Server is temporarily limiting requests (not your usage limit)".
        let whole = message.lowercased()
        if whole.contains("not your usage limit") { return nil }
        if whole.contains("hit your limit") || whole.contains("usage limit reached") { return .unknown }
        if whole.contains("shared budget") { return .spend }
        guard let range = message.range(of: #"(?i)hit your .{1,40}? limit"#, options: .regularExpression) else { return nil }
        let name = String(message[range].dropFirst("hit your ".count).dropLast(" limit".count))
        let lower = name.lowercased()
        // Organizations on usage-based billing read "individual usage limit" for the same cap.
        if lower.contains("spend") || lower.contains("credit") || lower.hasSuffix(" usage") { return .spend }
        switch lower {
        case "session", "5-hour": return .session
        case "weekly": return .weekly
        case "usage": return .unknown
        default: return .model(name)
        }
    }

    private static func scope(ofType type: String) -> Scope {
        switch type {
        case "five_hour": return .session
        case "seven_day": return .weekly
        case "seven_day_opus": return .model("Opus")
        case "seven_day_sonnet": return .model("Sonnet")
        case "overage": return .spend
        default: return .unknown
        }
    }

    /// The last limit record in a transcript's tail, if it is about a stop at `now`: Claude writes
    /// the file a moment late, and an older stop's record would name the wrong reset.
    static func record(inTranscript tail: Substring, now: Date = Date()) -> [String: Any]? {
        for line in tail.split(separator: "\n").reversed() where line.contains("\"quotaLimits\"") {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  json["error"] as? String == "rate_limit", let limits = json["quotaLimits"] as? [String: Any] else { continue }
            guard let written = (json["timestamp"] as? String).flatMap(timestamp), abs(now.timeIntervalSince(written)) < 120 else { return nil }
            return limits
        }
        return nil
    }

    static func timestamp(_ text: String) -> Date? {
        // Fractions come in any length, which the formatter doesn't take; none matter here.
        ISO8601DateFormatter().date(from: text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
    }

    /// The limit record behind a StopFailure payload. Only the conversation's own transcript is
    /// opened: the payload names both.
    static func record(forHook json: [String: Any], now: Date = Date()) -> [String: Any]? {
        guard json["hook_event_name"] as? String == "StopFailure", json["error"] as? String == "rate_limit",
              let id = json["session_id"] as? String, let path = json["transcript_path"] as? String,
              (path as NSString).lastPathComponent == "\(id).jsonl" else { return nil }
        return CodexUsage.tail(of: URL(fileURLWithPath: path)).flatMap { record(inTranscript: $0, now: now) }
    }
}

extension RateLimits {
    /// When the window `scope` names resets, if that is still ahead.
    func reset(of scope: LimitStop.Scope, now: Date = Date()) -> Date? {
        let date: Date?
        switch scope {
        case .session: date = fiveHourResets
        case .weekly: date = sevenDayResets
        case .model(let name): date = scoped?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.resets
        case .spend, .unknown: date = nil
        }
        return date.flatMap { $0 > now ? $0 : nil }
    }
}
