import Foundation

/// A question to the user that one or more calls are held on. An agent that retries the same call
/// joins the question already on screen, so the user is asked once and it is done once; when the
/// last caller gives up, the question goes away.
@MainActor
final class HeldQuestion {
    struct Waiter {
        let id = UUID()
        let call: String?
        let reply: @MainActor (ControlResponse) -> Void
    }

    fileprivate(set) var waiters: [Waiter] = []
    /// The user answered, or it was taken back: a later answer means nothing.
    fileprivate(set) var isSettled = false
    fileprivate var dismiss: (() -> Void)?
}

extension SessionStore {
    /// How long a question stays up. An agent told why can go on; one held for good can't.
    static let questionLimit: TimeInterval = 540

    /// Asks the user, then runs `action` if they allow it; every caller asking with the same `key`
    /// meanwhile gets the one reply it produces. `unanswered` is what holds if nobody answers in
    /// time. `onlyUser`: Phone Mode is no yes to it.
    func askUser(_ title: String, _ message: String, key: String, call: String?, declined: String,
                 unanswered: String = "Nothing was started", onlyUser: Bool = false,
                 limit: TimeInterval = SessionStore.questionLimit, reply: @escaping @MainActor (ControlResponse) -> Void,
                 action: @escaping (@escaping (ControlResponse) -> Void) -> Void) {
        let waiter = HeldQuestion.Waiter(call: call, reply: reply)
        let joined = agentTools.questions[key]
        let question = joined ?? HeldQuestion()
        question.waiters.append(waiter)
        HeldCalls.ifCallerLeaves(call, id: waiter.id) { [weak self] in self?.callerLeft(waiter.id, question: question, key: key) }
        // Settled already: the caller left before it got here, and there is nothing to ask.
        guard joined == nil, !question.isSettled else { return }

        agentTools.questions[key] = question
        agentTools.dismissQuestion = nil
        let answered: (Bool) -> Void = { [weak self] approved in
            guard let self, !question.isSettled else { return }
            question.isSettled = true
            guard approved else { return self.answer(question, key: key, .failure(declined)) }
            action { [weak self] response in self?.answer(question, key: key, response) }
        }
        if onlyUser {
            confirm(title, message, completion: answered)
        } else {
            confirmUnlessPhoneMode(title, message, completion: answered)
        }
        question.dismiss = agentTools.dismissQuestion
        agentTools.dismissQuestion = nil
        guard !question.isSettled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
            MainActor.assumeIsolated {
                self?.takeBack(question, key: key, .failure("the user hasn't answered in \(max(1, Int(limit / 60))) minutes, so Tako took the "
                    + "question down. \(unanswered). Tell them what you need, or go on without it"))
            }
        }
    }

    /// A yes several calls may be waiting for, each to go on by itself. Only the user gives it.
    /// `then` gets why not, or nil on a yes.
    func askUserForEach(_ title: String, _ message: String, key: String, call: String?, declined: String,
                        unanswered: String = "Nothing was started", then: @escaping @MainActor (DelegationError?) -> Void) {
        askUser(title, message, key: key, call: call, declined: declined, unanswered: unanswered, onlyUser: true,
                reply: { response in then(response.ok ? nil : DelegationError(response.error ?? declined)) },
                action: { respond in respond(.success()) })
    }

    private func callerLeft(_ id: UUID, question: HeldQuestion, key: String) {
        guard let index = question.waiters.firstIndex(where: { $0.id == id }) else { return }
        question.waiters.remove(at: index).reply(.failure("cancelled"))
        // Once allowed it is under way, and stays: cancelling never undoes what was started.
        if question.waiters.isEmpty { takeBack(question, key: key, .failure("cancelled")) }
    }

    private func takeBack(_ question: HeldQuestion, key: String, _ response: ControlResponse) {
        guard !question.isSettled else { return }
        question.isSettled = true
        answer(question, key: key, response)
        question.dismiss?()
    }

    private func answer(_ question: HeldQuestion, key: String, _ response: ControlResponse) {
        if agentTools.questions[key] === question { agentTools.questions[key] = nil }
        let waiters = question.waiters
        question.waiters = []
        for waiter in waiters {
            HeldCalls.finished(waiter.call, id: waiter.id)
            waiter.reply(response)
        }
    }
}
