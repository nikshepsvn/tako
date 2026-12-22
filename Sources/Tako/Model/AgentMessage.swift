import Foundation

/// Who sent a message. The id is what receipts and results follow: a label can be reused by
/// another terminal while the message is still on its way.
struct MessageSender: Codable, Equatable {
    /// Nil only when no open terminal answers to the label.
    let id: UUID?
    let label: String
}

/// One message to a terminal, from the moment Tako accepts it until its outcome: the same record
/// whether it waits in the queue, goes through Claude's channel or is typed.
struct AgentMessage: Codable, Equatable, Identifiable {
    /// Short, e.g. "m12": what the sender was told. Never reused, also not after a restart.
    let id: String
    let text: String
    /// Nil for the user, Tako itself or a digest.
    let from: MessageSender?
    let queuedAt: Date
    /// Its sender has been told it is still waiting, so that is said once, not every poll.
    var staleNoticed = false
    /// Its sender was told it isn't delivered yet, so it hears when it is.
    var toldWaiting = false
    /// An agent's message for a turn that a dialog interrupted: it goes in when the dialog clears,
    /// as it would have without one, instead of waiting for the turn to end.
    var steers = false

    var sender: String? { from?.label }

    /// How many ids were given out; saved with the queue so a restart doesn't repeat them.
    @MainActor static var issued = 0

    @MainActor init(text: String, from: MessageSender?, queuedAt: Date = Date()) {
        Self.issued += 1
        id = "m\(Self.issued)"
        self.text = text
        self.from = from
        self.queuedAt = queuedAt
    }
}

/// What became of a message. Each has one record, which ends in exactly one final outcome.
enum MessageOutcome: Equatable {
    /// Waiting in the target's queue for it to be free.
    case queued
    /// Handed to the target's channel, or typed and not submitted yet: not known to have arrived.
    case channelUnconfirmed
    /// Still queued after a long while; it lands when the target is free.
    case stillWaiting
    /// Submitted at the target's prompt, or confirmed by its channel.
    case delivered
    /// The target's own prompt hook reported it: the agent has read it.
    case seen
    /// Never accepted: the sender still has it.
    case refused(String)
    /// Waited too long to still be worth delivering.
    case expired(String)
    /// The target exited or closed before it arrived.
    case targetGone(String)
    /// Taken out of the queue.
    case dropped(String)

    var title: String {
        switch self {
        case .queued: return "queued"
        case .channelUnconfirmed: return "unconfirmed"
        case .stillWaiting: return "still waiting"
        case .delivered: return "delivered"
        case .seen: return "seen"
        case .refused: return "refused"
        case .expired: return "expired"
        case .targetGone: return "target gone"
        case .dropped: return "dropped"
        }
    }

    /// Settled: nothing more will happen to it (a delivered one may still be seen).
    var isFinal: Bool {
        switch self {
        case .queued, .channelUnconfirmed, .stillWaiting: return false
        default: return true
        }
    }

    /// Why it never arrived; nil when it did, or still may.
    var failure: String? {
        switch self {
        case .refused(let why), .expired(let why), .targetGone(let why), .dropped(let why): return why
        default: return nil
        }
    }
}

/// What a send came to at once, for whoever holds the text.
struct Delivery: Equatable {
    let id: String
    let outcome: MessageOutcome
    /// For the sender, in words.
    let reply: String

    /// Tako has the message. False means it doesn't, and the caller must keep the text.
    var accepted: Bool { outcome.failure == nil }
}

/// The most one message may hold. More is refused, never cut: a brief missing its last lines
/// reads as a whole one.
enum MessageLimit {
    static let characters = 8000

    static func refusal(_ text: String, what: String = "message") -> String? {
        guard text.count > characters else { return nil }
        return "not sent: the \(what) is \(text.count) characters and the limit is \(characters). "
            + "Write it to a file and send the path instead"
    }
}
