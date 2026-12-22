import Foundation

/// Agents whose box waits for a sign-in in the browser, in the order they came up. Boxes that start
/// together ask together: the user presses one button, and each page follows the one before it.
struct SignInQueue: Equatable {
    enum News: Equatable { case first, second, more, known }

    private(set) var waiting: [UUID] = []
    /// The one whose page the user has open; the next one's opens when it is done.
    private(set) var open: UUID?
    /// Asked for with a click before its page was known.
    private var wanted: Set<UUID> = []

    /// Others than `id` that wait.
    func others(than id: UUID) -> Int { waiting.filter { $0 != id }.count }

    /// Only the first two of a round are worth a notification.
    mutating func add(_ id: UUID) -> News {
        guard !waiting.contains(id) else { return .known }
        waiting.append(id)
        switch waiting.count {
        case 1: return .first
        case 2: return .second
        default: return .more
        }
    }

    mutating func want(_ id: UUID) { wanted.insert(id) }
    /// Whether the user already pressed the button for it; true once.
    mutating func isWanted(_ id: UUID) -> Bool { wanted.remove(id) != nil }

    mutating func opened(_ id: UUID) { open = id }

    /// Signed in: the next one to open, if the user was working through them.
    mutating func done(_ id: UUID) -> UUID? {
        waiting.removeAll { $0 == id }
        guard open == id else { return nil }
        open = nil
        return waiting.first
    }

    /// Its agent went without signing in: nothing opens by itself after that.
    mutating func drop(_ id: UUID) {
        wanted.remove(id)
        _ = done(id)
    }
}
