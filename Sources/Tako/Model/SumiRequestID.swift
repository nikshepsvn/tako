import Foundation

/// The short name a permission request has while it waits. Sumi is shown it with the wait and
/// hands it back with the answer. An agent's requests come one after another, and an answer can be
/// minutes late (it went by way of the user's phone), so without a name it would land on whichever
/// request is waiting by then.
extension SessionStore {
    /// The current request's name, made up when first asked for; nil when `session` waits on
    /// nothing answer_prompt can answer. It lasts while the request does, whether Tako holds the
    /// hook or let it go to the agent's own dialog.
    func requestID(_ session: TerminalSession) -> String? {
        guard case .needsInput(let reason) = session.state, !TerminalSession.isUsersOwn(reason),
              approvals[session.id] != nil || session.pendingRequest == reason else { return nil }
        if let id = session.requestID { return id }
        let id = String(UUID().uuidString.prefix(6)).lowercased()
        session.requestID = id
        return id
    }

    /// Why an answer meant for `id` can't go to what `session` waits on now; nil when it is the
    /// one, or when nothing here can be answered (answerForSumi says why).
    func requestMismatch(_ session: TerminalSession, _ id: String?) -> DelegationError? {
        guard session.delegation != nil, case .needsInput(let reason) = session.state, let current = requestID(session) else { return nil }
        let given = id?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard given != current else { return nil }
        sumiSaw(consentKeys(session))
        return DelegationError((given.isEmpty ? "pass request: the id of the request you are answering. "
                                    : "nothing was answered: request \(given) is over (answered, withdrawn or expired). ")
            + "@\(session.label) is waiting now on: \(waitDescription(session, reason: reason)). "
            + "If your answer is for this one, call answer_prompt with request \"\(current)\"; an answer the user gave to another request doesn't count for it")
    }
}
