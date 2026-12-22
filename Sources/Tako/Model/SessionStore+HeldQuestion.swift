import Foundation

/// A question to the user that one or more calls are held on. An agent that retries the same call
/// joins the question already on screen, so the user is asked once and it is done once; when the
/// last caller gives up, the question goes away.
@MainActor
final class HeldQuestion {
    struct Waiter {
        let id = UUID()
        let call: String?
        let reply: ControlServer.Reply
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
    /// meanwhile gets the one reply it produces.
    func askUser(_ title: String, _ message: String, key: String, call: String?, declined: String,
                 limit: TimeInterval = SessionStore.questionLimit, reply: @escaping ControlServer.Reply,
                 action: @escaping (@escaping (ControlResponse) -> Void) -> Void) {
        let waiter = HeldQuestion.Waiter(call: call, reply: reply)
        let joined = agentTools.questions[key]
        let question = joined ?? HeldQuestion()
        question.waiters.append(waiter)
        HeldCalls.ifCallerLeaves(call) { [weak self] in self?.callerLeft(waiter.id, question: question, key: key) }
        guard joined == nil else { return }

        agentTools.questions[key] = question
        agentTools.dismissQuestion = nil
        confirmUnlessPhoneMode(title, message) { [weak self] approved in
            guard let self, !question.isSettled else { return }
            question.isSettled = true
            guard approved else { return self.answer(question, key: key, .failure(declined)) }
            action { [weak self] response in self?.answer(question, key: key, response) }
        }
        question.dismiss = agentTools.dismissQuestion
        agentTools.dismissQuestion = nil
        guard !question.isSettled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
            MainActor.assumeIsolated {
                self?.takeBack(question, key: key, .failure("the user hasn't answered in \(max(1, Int(limit / 60))) minutes, so Tako took the "
                    + "question down. Nothing was started. Tell them what you need, or go on without it"))
            }
        }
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
            HeldCalls.finished(waiter.call)
            waiter.reply(response)
        }
    }
}
