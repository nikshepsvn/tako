import Foundation

/// The user's yes to a move: for how long it holds, and for what price.
struct MoveYes: Equatable, Sendable {
    static let lasts: TimeInterval = 600

    /// As the question said it.
    var cost: CloudStart?
    var at: Date
    /// When the agent got its place on the box; one that is on a box already keeps the one it has.
    var placed: Date

    /// Why the user has to be asked again before the move goes on; nil when the yes covers it.
    func lapsed(for cost: CloudStart?, now: Date) -> String? {
        // A clock that was set back proves nothing.
        if now.timeIntervalSince(at) >= Self.lasts || now < at { return "you said yes more than 10 minutes ago" }
        guard let cost else { return nil }
        guard let agreed = self.cost else { return "its box costs money now" }
        if agreed.boxRuns, !cost.boxRuns { return "its box ran when you said yes, and doesn't now" }
        return cost.dollarsPerHour > agreed.dollarsPerHour ? "its box costs more than when you said yes" : nil
    }

    /// Whether the place on the box is still kept for the agent (`BoxPlaces`).
    func holdsPlace(now: Date) -> Bool { now >= placed && now.timeIntervalSince(placed) < BoxPlaces.claimLasts }
}

/// What `MovingAgent.settle` came to.
struct MoveSettled: Equatable {
    var project: CloudProject
    /// The user was asked again, so meanwhile the agent may have been given something to do.
    var asked = false
    var interrupting = false
}
