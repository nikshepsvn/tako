import Foundation

/// boat includes a number of starts a minute, an hour and a day in its plans and takes money from
/// the account's wallet for each one above it. Tako waits out a full minute, and pays for a start
/// only after the user's own click, with the price on today's spend before boat is asked.
struct ExtraStart: Codable, Equatable {
    var id = UUID().uuidString
    /// The box's key. Nothing a box runs on or a project's cap counts: only today's limit.
    var key: String
    var at: Date
    var dollars: Double
}

/// What the user is asked before a start that costs extra.
struct ExtraStartOffer: Equatable, Sendable {
    var dollars: Double
    /// Which of boat's numbers is used up.
    var reason: String
    var spent: Double
    var limit: Double

    func title(_ project: String) -> String { "Pay \(CloudSettings.dollars(dollars)) extra to start a cloud box for \(project)?" }
    var question: String {
        "This start takes \(CloudSettings.dollars(dollars)) from your boat wallet, besides what the box costs while it runs, because \(reason). "
            + "It counts towards today's cloud limit: \(CloudSettings.dollars(spent)) of \(CloudSettings.dollars(limit)) is used. "
            + "If you don't pay, nothing starts, and you can try again later."
    }
}

extension BoxAccountLimits {
    /// One of the stretches boat counts starts over: the last 60 seconds, 60 minutes or 24 hours.
    struct Window: Equatable, Sendable {
        var limit: Int?
        var remaining: Int?
        var isFull: Bool { remaining.map { $0 <= 0 } ?? false }
        /// Only when boat says so.
        var hasRoom: Bool { remaining.map { $0 > 0 } ?? false }
    }

    enum NextStart: Equatable {
        case go
        /// Tako's own starts under way could use up what is left: look again when they are over.
        case lookAgain
        /// Free again within a minute.
        case waitAMinute
        case costs(Double)
    }

    /// `taken`: starts of Tako's that this answer may not have counted yet.
    func nextStart(taken: Int) -> NextStart {
        // No price: boat would refuse the start, which costs nothing, or doesn't say.
        guard let dollars = nextStartDollars else { return .go }
        if dollars <= 0 {
            guard taken > 0, let least = [minute, hour, day].compactMap(\.remaining).min() else { return .go }
            return least > taken ? .go : .lookAgain
        }
        if taken > 0 { return .lookAgain }
        return minute.isFull && hour.hasRoom && day.hasRoom ? .waitAMinute : .costs(dollars)
    }

    /// Whether a start is surely included, by an answer a few minutes old: boat named no price, and
    /// every stretch has more left than Tako has started since. What boat doesn't say is no room.
    func hasClearRoom(taken: Int) -> Bool {
        nextStartDollars.map { $0 <= 0 } == true && [minute, hour, day].allSatisfy { ($0.remaining ?? 0) > taken }
    }

    /// The longest full stretch, which takes longest to have room again.
    var usedUp: String {
        for (window, name) in [(day, "a day"), (hour, "an hour"), (minute, "a minute")] where window.isFull {
            return "your boat plan's \(window.limit.map { "\($0) " } ?? "")included starts \(name) are used up"
        }
        return "your boat plan's included starts are used up"
    }
}
