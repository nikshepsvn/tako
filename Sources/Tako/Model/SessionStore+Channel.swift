import Foundation

/// Channel delivery: each Claude session's `ht mcp` long-polls for messages and pushes them into
/// Claude as channel events. A hand-off used to count as delivered, but a poller that died with
/// a message in hand lost it silently. A poller new enough to confirm acknowledges each message
/// once it has written it to Claude; only then is it recorded delivered, and one not confirmed
/// within `channelConfirmWindow` is typed instead. An older `ht` never acks, and keeps the old
/// behaviour.
extension SessionStore {
    /// How long a queued message waits for a poller to pick it up before it is typed instead.
    static let channelPickupWindow: TimeInterval = 15
    /// How long a confirming poller has to acknowledge a message it picked up.
    static let channelConfirmWindow: TimeInterval = 30

    /// A poll from `session`'s MCP server. `acks` (nil from an older `ht`) confirms what the
    /// previous poll handed it.
    func subscribeChannel(_ session: TerminalSession, acks: [String]? = nil, reply: @escaping ControlServer.Reply) {
        channelLastSeen[session.id] = Date()
        if let acks {
            channelConfirming.insert(session.id)
            acks.forEach { channelConfirmed($0, by: session) }
        } else {
            channelConfirming.remove(session.id)
        }
        if let queued = channelInbox.removeValue(forKey: session.id), !queued.isEmpty {
            reply(handOff(queued, to: session))
            return
        }
        channelWaiters.removeValue(forKey: session.id)?(ControlResponse.success())
        channelWaiters[session.id] = reply
        let token = UUID()
        channelWaiterTokens[session.id] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self, self.channelWaiterTokens[session.id] == token,
                  let waiting = self.channelWaiters.removeValue(forKey: session.id) else { return }
            self.channelWaiterTokens[session.id] = nil
            waiting(ControlResponse.success())
        }
    }

    /// Forgets a session's channel: its MCP server is gone (closed or restarted). Returns the
    /// messages it never picked up.
    @discardableResult
    func dropChannel(for session: TerminalSession) -> [AgentMessage] {
        channelWaiters.removeValue(forKey: session.id)?(ControlResponse.success())
        channelWaiterTokens[session.id] = nil
        channelLastSeen[session.id] = nil
        channelConfirming.remove(session.id)
        messagesChanged()
        return channelInbox.removeValue(forKey: session.id) ?? []
    }

    /// Handed to `session`'s poller and never confirmed, for when nothing can confirm them any more.
    private func takeUnconfirmed(by session: TerminalSession) -> [AgentMessage] {
        let taken = channelUnconfirmed.filter { $0.value.session == session.id }
        taken.keys.forEach { channelUnconfirmed[$0] = nil }
        if !taken.isEmpty { messagesChanged() }
        return taken.values.map(\.message).sorted { $0.queuedAt < $1.queuedAt }
    }

    /// The session exited or closed: its channel's messages end here.
    func channelEnded(for session: TerminalSession, reason: String) {
        dropChannel(for: session).forEach { messageOutcome($0, to: session, .targetGone(reason)) }
        takeUnconfirmed(by: session).forEach {
            messageOutcome($0, to: session, .targetGone(reason + " before confirming it; it may have read it"))
        }
    }

    /// Pushes a message as a channel event when the session's channel is live. Returns false when
    /// the session has no channel, so the caller types the message instead.
    func pushViaChannel(_ message: AgentMessage, to session: TerminalSession) -> Bool {
        // A poller from before a restart, sleep or exit can look fresh for a minute while its
        // socket is already gone: only a running agent's channel counts.
        if case .exited = session.state { return false }
        guard Self.channelsEnabled, session.kind == .claude, !session.isAsleep, session.state != .starting,
              let seen = channelLastSeen[session.id], Date().timeIntervalSince(seen) < 60 else { return false }
        // At rest, a channel event starts a turn of its own with no prompt hook to say whose it is;
        // mid-turn, it lands inside the user's turn, where it could pose as the user asking. Either
        // way the rest of this turn no longer counts as the user's for user_requested.
        if session.isSumi { session.turnFromUser = false }
        oweTurn(session, for: message.id)
        if let waiter = channelWaiters.removeValue(forKey: session.id) {
            waiter(handOff([message], to: session))
            return true
        }
        channelInbox[session.id, default: []].append(message)
        messagesChanged()
        // A poller that died inside the freshness window never drains this: if the message is
        // still waiting, call the channel dead and type it instead.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.channelPickupWindow) { [weak self, weak session] in
            guard let self, let session else { return }
            self.channelPickupDue(message.id, to: session)
        }
        return true
    }

    /// Nobody picked the message up in time.
    func channelPickupDue(_ id: String, to session: TerminalSession) {
        guard var inbox = channelInbox[session.id], let index = inbox.firstIndex(where: { $0.id == id }) else { return }
        let message = inbox.remove(at: index)
        channelInbox[session.id] = inbox.isEmpty ? nil : inbox
        channelLastSeen[session.id] = nil
        retype(message, into: session)
    }

    /// The channel failed `message`: the same message, with its id and sender, is typed.
    private func retype(_ message: AgentMessage, into session: TerminalSession) {
        session.turnLog.forgive(message.id)
        let delivery = session.accept(message)
        messagesChanged()
        if delivery.accepted {
            logMessage(message, to: session, .queued, via: "typed: the channel didn't confirm it")
        } else {
            messageOutcome(message, to: session, .targetGone("@\(session.label) exited"))
        }
    }

    /// Whether `session`'s poller confirms delivery, so a hand-off isn't yet "delivered".
    func channelConfirms(_ session: TerminalSession) -> Bool { channelConfirming.contains(session.id) }

    private func handOff(_ messages: [AgentMessage], to session: TerminalSession) -> ControlResponse {
        var response = ControlResponse.success()
        response.messages = messages.map(\.text)
        response.messageIDs = messages.map(\.id)
        guard channelConfirming.contains(session.id) else {
            // An older `ht` never confirms: handing over is as far as Tako can follow it.
            messages.forEach { messageOutcome($0, to: session, .delivered, via: "channel") }
            return response
        }
        for message in messages {
            channelUnconfirmed[message.id] = (session.id, message)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.channelConfirmWindow) { [weak self] in
                self?.channelConfirmationDue(message.id)
            }
        }
        messagesChanged()
        return response
    }

    private func channelConfirmed(_ id: String, by session: TerminalSession) {
        guard let pending = channelUnconfirmed[id], pending.session == session.id else { return }
        channelUnconfirmed[id] = nil
        messageOutcome(pending.message, to: session, .delivered, via: "channel")
        messagesChanged()
    }

    /// The poller took the message but never said it reached Claude: the channel is called dead
    /// (later messages are typed until it polls again) and this one is typed instead.
    func channelConfirmationDue(_ id: String) {
        guard let pending = channelUnconfirmed.removeValue(forKey: id) else { return }
        messagesChanged()
        // Closing the terminal already told the sender.
        guard let session = sessions.first(where: { $0.id == pending.session }) else { return }
        channelLastSeen[session.id] = nil
        retype(pending.message, into: session)
    }
}
