import Foundation

/// Read-mostly views of v2 state for the interface: the team board, remembered approvals, the
/// sessions waiting on the user, and Tako's stray processes. Nothing here changes behavior;
/// each accessor reads what the tools already keep.
extension SessionStore {
    /// The project's board as it stands: live claims (expired ones dropped) and its notes.
    func teamBoard(for session: TerminalSession) -> TeamBoard {
        board(projectKey(for: session))
    }

    /// Requests the user answered in this project, newest first.
    func rememberedApprovals(for session: TerminalSession) -> [(key: String, record: ApprovalMemory.Record)] {
        let keys = sumiBrain.approvals.projects[approvalProject(session)] ?? [:]
        return keys.sorted { $0.value.lastAt > $1.value.lastAt }.map { (key: $0.key, record: $0.value) }
    }

    /// Stops answering `key` from memory in this project; the next such request asks again.
    func forgetApproval(_ key: String, for session: TerminalSession) {
        _ = sumiBrain.approvals.forget(project: approvalProject(session), key: key)
        objectWillChange.send()
    }

    /// Sessions that need the user, longest waiting first: who the coalesced badge stands for.
    var waitingSessions: [TerminalSession] {
        sessions.filter { $0.state.needsAttention && !$0.isSumi }.sorted { $0.stateChangedAt < $1.stateChangedAt }
    }

    /// Lists what Tako started whose terminal is gone, off the main thread.
    func scanOrphans(_ completion: @escaping @MainActor ([OrphanProcess]) -> Void) {
        let live = Set(sessions.map(\.id.uuidString))
        DispatchQueue.global(qos: .userInitiated).async {
            let found = Orphans.scan(live: live)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(found) } }
        }
    }
}

/// Where ⌘J goes: whoever is blocked on the user, then what failed, then what finished unseen,
/// the longest-waiting first in each.
enum AttentionOrder {
    enum Rank: Int { case blocked, failed, unread }

    struct Item: Equatable {
        var id: UUID
        var rank: Rank?
        var since: Date
    }

    static func sorted(_ items: [Item]) -> [Item] {
        items.filter { $0.rank != nil }
            .sorted { ($0.rank?.rawValue ?? 0, $0.since) < ($1.rank?.rawValue ?? 0, $1.since) }
    }

    /// The one after the selected session, so pressing it again visits every one of them; from
    /// anywhere else, the first. Nil when nothing wants the user.
    static func next(_ items: [Item], after selected: UUID?) -> UUID? {
        let order = sorted(items)
        guard let index = order.firstIndex(where: { $0.id == selected }) else { return order.first?.id }
        return order[(index + 1) % order.count].id
    }
}

extension AttentionOrder.Item {
    @MainActor init(_ session: TerminalSession) {
        var rank: AttentionOrder.Rank?
        if session.state.needsAttention { rank = .blocked } else if session.unread {
            if case .failed = session.state { rank = .failed } else { rank = .unread }
        }
        self.init(id: session.id, rank: rank, since: session.stateChangedAt)
    }
}

extension TerminalSession {
    /// Stopped at the folder-trust prompt.
    var asksTrust: Bool { state == .needsInput(Self.trustReason) }

    /// What VoiceOver says for this agent's row: who, what state, and what it is asking, whole.
    var spokenReadout: String {
        var parts = [label, statusWord]
        if state.needsAttention {
            if let place = approvalPlace?.text { parts.append("request \(place)") }
            if let plan = pendingPlan {
                parts.append("plan ready: " + plan)
            } else if let question = pendingQuestion {
                parts += question.items.map(\.question)
            } else if let request = pendingDetail {
                if let risk = request.risk { parts.append("careful, \(risk)") }
                parts.append(request.excerpt().text)
            } else if let detail = pendingRequest ?? state.detail {
                parts.append(detail)
            }
        }
        return parts.joined(separator: ", ")
    }

    /// The oldest message still waiting for this agent, and whether its sender was told it's stale.
    var queueSummary: (count: Int, oldest: Date?, stale: Bool) {
        (queue.count, queue.map(\.queuedAt).min(), queue.contains { $0.staleNoticed })
    }
}
