import Foundation

/// What became of the messages each agent sent, for its Activity tab: the sender's side of the
/// receipts Tako types back to it. In memory and bounded (`perSender` per agent, `senders`
/// agents), so it costs nothing when nobody messages; events.jsonl keeps the durable record.
@MainActor
final class SentMessageLog: ObservableObject {
    static let perSender = 20
    static let senders = 40

    typealias Outcome = MessageOutcome

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        /// Tako's id for it, e.g. "m12".
        var messageID: String?
        let target: String
        let preview: String
        let sentAt: Date
        var outcome: Outcome
        var updatedAt: Date
    }

    /// Sender's session → its messages, newest last. By id: a label can pass to another terminal.
    @Published private(set) var bySender: [UUID: [Entry]] = [:]
    /// Message id → sender, to find an entry when its outcome arrives.
    private var senderOf: [String: UUID] = [:]

    func entries(for sender: UUID) -> [Entry] { bySender[sender] ?? [] }

    func record(_ entry: Entry, from sender: UUID) {
        var list = bySender[sender] ?? []
        list.append(entry)
        if list.count > Self.perSender {
            for old in list.prefix(list.count - Self.perSender) { if let id = old.messageID { senderOf[id] = nil } }
            list.removeFirst(list.count - Self.perSender)
        }
        bySender[sender] = list
        if let id = entry.messageID { senderOf[id] = sender }
        if bySender.count > Self.senders, let stalest = bySender.min(by: { ($0.value.last?.updatedAt ?? .distantPast) < ($1.value.last?.updatedAt ?? .distantPast) })?.key {
            for old in bySender.removeValue(forKey: stalest) ?? [] { if let id = old.messageID { senderOf[id] = nil } }
        }
    }

    /// A later outcome for message `id`. Ignored for messages no agent sent, or already settled
    /// (a late "still waiting" mustn't undo "delivered"); only "delivered" goes on to "seen".
    func update(_ id: String, _ outcome: Outcome, at now: Date = Date()) {
        guard let sender = senderOf[id], var list = bySender[sender],
              let index = list.lastIndex(where: { $0.messageID == id }) else { return }
        let current = list[index].outcome
        guard !current.isFinal || (current == .delivered && outcome == .seen) else { return }
        list[index].outcome = outcome
        list[index].updatedAt = now
        bySender[sender] = list
    }
}

extension SessionStore {
    /// Opens a message's record: what its sender sees in its Activity tab, and a line in
    /// events.jsonl. `messageOutcome` closes it.
    func noteSent(_ message: AgentMessage, to target: TerminalSession, _ outcome: MessageOutcome) {
        logMessage(message, to: target, outcome)
        guard let sender = message.from?.id else { return }
        sentMessages.record(.init(messageID: message.id, target: target.label, preview: Self.preview(message),
                                  sentAt: message.queuedAt, outcome: outcome, updatedAt: Date()), from: sender)
    }

    /// The message without the "Message from @…:" Tako put before it.
    private static func preview(_ message: AgentMessage) -> String {
        guard message.text.hasPrefix(agentMessagePrefix), let colon = message.text.range(of: "): ") else {
            return String(message.text.prefix(120))
        }
        return String(message.text[colon.upperBound...].prefix(120))
    }

    /// One line per change of a message's state, never its text. `final` is true exactly once.
    func logMessage(_ message: AgentMessage, to target: TerminalSession, _ outcome: MessageOutcome, via path: String? = nil) {
        var fields: [String: Any] = [
            "id": message.id, "from": message.from.map(currentLabel) ?? "-", "to_session": target.id.uuidString,
            "outcome": outcome.title, "final": outcome.isFinal && outcome != .seen,
            "waited_s": Int(Date().timeIntervalSince(message.queuedAt)),
        ]
        if let sender = message.from?.id { fields["from_session"] = sender.uuidString }
        if let path { fields["via"] = path }
        EventLog.record("message", session: target.label,
                        "\(message.id) \(outcome.title)" + (outcome.failure.map { ": " + $0 } ?? ""), fields: fields)
    }

    /// What the sender is called now, or was when it closed.
    func currentLabel(_ sender: MessageSender) -> String {
        sessions.first { $0.id == sender.id }?.label ?? sender.label
    }

    /// The terminal behind a label a caller passed as the sender.
    func sender(labeled label: String) -> MessageSender {
        MessageSender(id: sessions.first { $0.label == label }?.id, label: label)
    }
}

extension MessageSender {
    @MainActor init(_ session: TerminalSession) { self.init(id: session.id, label: session.label) }
}
