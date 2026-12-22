import Foundation

/// Raising the daily limit for one day. Only the user's own click does it (the Run menu, or the
/// button on the warning): it is in no tool, no `ht` command and nothing Sumi or an agent can ask
/// for. At midnight the usual limit counts again.
extension CloudSettings {
    static let raisedKey = "cloudRaisedToday"
    static let raiseTodayHint = "\"Raise Today's Cloud Limit\" in the Run menu lifts it until midnight. "

    /// What boxes may cost today: the daily limit, or what the user raised it to for today.
    static var todaysDollars: Double { todaysDollars(now: Date()) }

    static func todaysDollars(now: Date, calendar: Calendar = .current) -> Double {
        guard let raised = UserDefaults.standard.dictionary(forKey: raisedKey), let dollars = raised["dollars"] as? Double,
              let on = raised["on"] as? Date, calendar.isDate(on, inSameDayAs: now) else { return dailyDollars }
        return max(dailyDollars, dollars)
    }

    /// One more day's worth.
    static func raisedLimit(now: Date = Date()) -> Double { todaysDollars(now: now) + dailyDollars }

    /// `from`: the limit the user was shown. A second click on the same offer, or one on a banner
    /// from yesterday, changes nothing. Returns the new limit.
    @discardableResult
    static func raiseToday(from shown: Double, offered: Date = Date(), now: Date = Date(), calendar: Calendar = .current) -> Double? {
        guard calendar.isDate(offered, inSameDayAs: now), abs(shown - todaysDollars(now: now, calendar: calendar)) < 0.005 else { return nil }
        let dollars = shown + dailyDollars
        UserDefaults.standard.set(["dollars": dollars, "on": now] as [String: Any], forKey: raisedKey)
        return dollars
    }
}

/// Today's limit stopped boxes: one notification for all of them, with the button to raise it.
struct LimitReached: Equatable {
    var boxes: Int
    var limit: Double

    var title: String { "Today's cloud limit is reached" }
    var body: String {
        "\(boxes) box\(boxes == 1 ? "" : "es") stopped at \(CloudSettings.dollars(limit)); files on \(boxes == 1 ? "it" : "them") are kept. "
            + "The limit starts again at midnight. You can raise it for today to \(CloudSettings.dollars(limit + CloudSettings.dailyDollars))."
    }

    /// Said once for each limit and day: a box that takes a minute longer to stop is no news.
    struct Said {
        private var last: (limit: Double, on: Date)?

        mutating func news(_ stopped: [String: BoxStop], now: Date = Date(), calendar: Calendar = .current) -> LimitReached? {
            let limits = stopped.values.compactMap { if case .dailyLimit(let dollars) = $0 { return dollars } else { return nil } }
            guard let limit = limits.max() else { return nil }
            if let last, last.limit == limit, calendar.isDate(last.on, inSameDayAs: now) { return nil }
            last = (limit, now)
            return LimitReached(boxes: limits.count, limit: limit)
        }
    }
}

extension LimitAhead {
    var title: String { "Cloud limit reached in about \(minutesLeft) min" }

    var body: String {
        let running = "\(boxes) box\(boxes == 1 ? " is" : "es are") running"
        return "\(CloudSettings.dollars(spent)) of today's \(CloudSettings.dollars(limit)) is used and \(running). "
            + "At the limit they stop; files on them are kept. You can raise it for today to \(CloudSettings.dollars(limit + CloudSettings.dailyDollars))."
    }
}
