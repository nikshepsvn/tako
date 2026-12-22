import Foundation

/// The messages still on their way when Tako stopped, in ~/.tako/messages.json beside the
/// sessions. A queued message used to be lost with the app, its sender believing it would land.
struct SavedMessages: Codable, Equatable {
    struct Item: Codable, Equatable {
        let target: UUID
        /// For the receipt, should the target not come back.
        let targetLabel: String
        let message: AgentMessage
        /// Handed over and not confirmed: it may have arrived, so it is never sent again.
        let handedOver: Bool
    }

    /// The last message id given out, so the next run doesn't repeat one.
    var issued: Int
    var items: [Item]
}

extension SessionStore {
    /// A message older than this when Tako starts again is about work long since moved on.
    static let messageLifetime: TimeInterval = 24 * 3600

    var messagesFile: URL { stateDirectory.appendingPathComponent("messages.json") }

    /// What is on its way right now, by terminal.
    func messagesInFlight() -> SavedMessages {
        var items = messagesHeld
        // A task for a Chrome helper is dropped with it, never asked again.
        for session in sessions where !session.isChromeHelper {
            func add(_ messages: [AgentMessage], handedOver: Bool) {
                items += messages.map { .init(target: session.id, targetLabel: session.label, message: $0, handedOver: handedOver) }
            }
            add(channelUnconfirmed.values.filter { $0.session == session.id }.map(\.message).sorted { $0.queuedAt < $1.queuedAt }, handedOver: true)
            // Typed and not submitted: on this Mac the prompt goes with Tako and the text with it. A
            // cloud agent's prompt outlives Tako and still holds it.
            add([session.pendingReturn?.message].compactMap { $0 }, handedOver: session.spec.isCloud)
            add(channelInbox[session.id] ?? [], handedOver: false)
            add(session.queue, handedOver: false)
        }
        return SavedMessages(issued: AgentMessage.issued, items: items)
    }

    /// Something on its way changed: writes the file at once, without persist's delay, so a crash
    /// can't bring back a message that was delivered.
    func messagesChanged() {
        guard mayPersist, !messagesFrozen else { return }
        let saved = messagesInFlight(), url = messagesFile
        Self.persistQueue.async { Self.write(saved, to: url) }
    }

    /// Quitting: the last write. The agents stopping next would otherwise count as having exited,
    /// and take what is queued for them with them.
    func flushMessages() {
        guard mayPersist, !messagesFrozen else { return }
        let saved = messagesInFlight(), url = messagesFile
        messagesFrozen = true
        Self.persistQueue.sync { Self.write(saved, to: url) }
    }

    nonisolated private static func write(_ saved: SavedMessages, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(saved) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("tako: couldn't save queued messages: %@", String(describing: error))
        }
    }

    /// With the saved sessions, before anything writes: held until those are back, the last run's
    /// messages are in every write meanwhile, beside the new ones. In a run that saves nothing they
    /// stay in the file: sent now, they would be sent again by the next run.
    func readSavedMessages() {
        guard mayPersist, let data = try? Data(contentsOf: messagesFile) else { return }
        do {
            let saved = try JSONDecoder().decode(SavedMessages.self, from: data)
            AgentMessage.issued = max(AgentMessage.issued, saved.issued)
            messagesHeld = saved.items
        } catch {
            EventLog.record("message", "couldn't read the saved messages: \(error)")
        }
    }

    /// Once the sessions are back: what was held for them goes on.
    func restoreMessages() {
        let items = messagesHeld
        guard !items.isEmpty else { return }
        messagesHeld = []
        applyRestored(SavedMessages(issued: 0, items: items))
    }

    /// Not here, but not known to be gone: still to be recreated, or maybe one of the saved
    /// sessions this build can't read.
    func mayComeBack(_ id: UUID) -> Bool {
        guard !sessions.contains(where: { $0.id == id }) else { return false }
        return restoration.waiting[id] != nil || restoration.hidesSessions
    }

    /// Keeps `message` for a session that may come back.
    func holdMessage(_ message: AgentMessage, for target: UUID, label: String) {
        messagesHeld.append(.init(target: target, targetLabel: label, message: message, handedOver: false))
        EventLog.record("message", session: label, "\(message.id) held until @\(label) is back",
                        fields: ["id": message.id, "from": message.sender ?? "-", "to_session": target.uuidString, "outcome": "queued", "final": false])
        messagesChanged()
    }

    /// Queues the saved messages again. One that may have arrived is not sent twice, and one whose
    /// terminal is gone, or that is too old, ends here; the sender hears of both.
    func applyRestored(_ saved: SavedMessages, now: Date = Date()) {
        AgentMessage.issued = max(AgentMessage.issued, saved.issued)
        // One write at the end, not one per terminal while the rest are in no list.
        messagesFrozen = true
        var waiting: [UUID: [AgentMessage]] = [:]
        var ended: [(SavedMessages.Item, MessageOutcome)] = []
        for item in saved.items {
            if mayComeBack(item.target) {
                messagesHeld.append(item)
            } else if !sessions.contains(where: { $0.id == item.target }) {
                ended.append((item, .targetGone("@\(item.targetLabel) didn't come back when Tako restarted")))
            } else if item.handedOver {
                ended.append((item, .expired("Tako restarted before it was confirmed; it may have arrived, so check before resending")))
            } else if now.timeIntervalSince(item.message.queuedAt) > Self.messageLifetime {
                ended.append((item, .expired("it waited over \(Int(Self.messageLifetime / 3600)) hours")))
            } else {
                waiting[item.target, default: []].append(item.message)
            }
        }
        for session in sessions { if let messages = waiting[session.id] { session.restoreQueue(messages) } }
        for (item, outcome) in ended { endRestored(item, outcome) }
        messagesFrozen = false
        messagesChanged()
    }

    /// A session held back at launch is here now: what was saved for it goes on.
    func releaseHeldMessages(for id: UUID) {
        let items = messagesHeld.filter { $0.target == id }
        guard !items.isEmpty else { return }
        messagesHeld.removeAll { $0.target == id }
        applyRestored(SavedMessages(issued: 0, items: items))
    }

    private func endRestored(_ item: SavedMessages.Item, _ outcome: MessageOutcome) {
        if let target = sessions.first(where: { $0.id == item.target }) { return messageOutcome(item.message, to: target, outcome) }
        EventLog.record("message", session: item.targetLabel, "\(item.message.id) \(outcome.title)",
                        fields: ["id": item.message.id, "from": item.message.sender ?? "-", "to_session": item.target.uuidString,
                                 "outcome": outcome.title, "final": true])
        guard let id = item.message.from?.id, let sender = sessions.first(where: { $0.id == id }) else { return }
        let waited = Int(Date().timeIntervalSince(item.message.queuedAt))
        _ = sender.deliver("Tako: " + Self.receipt(item.message, target: item.targetLabel, outcome: outcome, waited: waited), from: nil)
    }
}
