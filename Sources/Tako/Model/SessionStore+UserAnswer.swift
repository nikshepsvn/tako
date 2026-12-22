import AppKit

/// A request the user has open at its full length.
struct OpenedRequest: Equatable {
    let id: RequestDetail.ID
    /// When Allow opened it, instead of allowing what the card wasn't showing. Nil when the user
    /// opened it to read.
    var byAllow: Date?
}

/// What pressing Allow or Deny came to.
enum AnswerPress: Equatable {
    /// The request was opened instead: the part it is flagged for was out of sight.
    case readFirst
    case answered
}

/// Which agent the Allow and Deny shortcuts answer.
enum AnswerTarget {
    struct Item: Equatable {
        var id: UUID
        var isWaiting: Bool
        var since: Date
        /// Another of its requests is about to take the place of the one just answered.
        var hasMoreInLine: Bool
    }

    /// The selected agent if it's waiting, otherwise the one that has waited longest. Nobody while
    /// the selected agent's next request is on its way: a second press is meant for that one, not
    /// for some other agent's request the user hasn't seen.
    static func choose(_ items: [Item], selected: UUID?) -> UUID? {
        if let current = items.first(where: { $0.id == selected }) {
            if current.isWaiting { return current.id }
            if current.hasMoreInLine { return nil }
        }
        return items.filter(\.isWaiting).min { $0.since < $1.since }?.id
    }
}

extension SessionStore {
    /// Presses closer together than this are one: a double-click must not open and allow at once.
    static let samePress: TimeInterval = 0.7

    /// The user pressed Allow, Always Allow or Deny. While the card hides what a request is
    /// flagged for, the first press opens it and only a later one allows it.
    func pressAnswer(_ session: TerminalSession, _ answer: PromptAnswer, reason: String? = nil,
                     now: Date = Date()) -> Result<AnswerPress, TerminalSession.PromptError> {
        if answer != .deny, session.pendingPlan == nil, let request = session.pendingDetail, request.hidesRisk {
            guard let opened = session.openedRequest, opened.id == request.id else {
                session.openedRequest = OpenedRequest(id: request.id, byAllow: now)
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                    .announcement: "Not allowed yet. " + Self.readFirst, .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ])
                return .success(.readFirst)
            }
            if let at = opened.byAllow, now.timeIntervalSince(at) < Self.samePress { return .success(.readFirst) }
        }
        return self.answer(session, answer, reason: reason).map { _ in .answered }
    }

    static let readFirst = "Read the whole request, then press Allow again."

    /// The agent the Allow and Deny shortcuts are for right now.
    var answerTarget: TerminalSession? {
        let items = sessions.map {
            AnswerTarget.Item(id: $0.id, isWaiting: $0.state.needsAttention, since: $0.stateChangedAt,
                              hasMoreInLine: queuedApprovals[$0.id]?.isEmpty == false)
        }
        let id = AnswerTarget.choose(items, selected: selectedID)
        return sessions.first { $0.id == id }
    }

    /// Why nobody but the user may allow this request: the agent didn't say what it is about, or
    /// `RiskyRequest` objects to it.
    func whyLeftToUser(_ session: TerminalSession, _ approval: PendingApproval) -> String? {
        approval.unnamed ?? RiskyRequest.reason(tool: approval.toolName, request: approval.request, workspace: session.spec.workPath)
    }
}
