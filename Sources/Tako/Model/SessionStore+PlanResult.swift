import Foundation

/// What an agent said of its plan task when it ended a turn. Every brief asks for one line,
/// "TASK t1: done" or "TASK t1: blocked: why", so a task moves on the agent's word and not on
/// any turn's end: that may be a question, the user's own prompt, or a pause halfway.
enum PlanResult: Equatable {
    case done
    case blocked(String)

    static func request(_ id: String) -> String {
        " When this task is finished, end your reply with the line \"TASK \(id): done\"; if you can't finish it, with \"TASK \(id): blocked: <why>\"."
    }

    /// What the agent said with task_result, which names no task.
    init(_ report: TaskReport) {
        switch report.status {
        case .done: self = .done
        case .blocked: self = .blocked(report.summary)
        case .question: self = .blocked("it asks: " + report.summary)
        }
    }

    /// The last such line for `id` in the agent's reply, with or without Markdown around it.
    init?(_ reply: String?, id: String) {
        guard let reply else { return nil }
        let head = "task \(id):"
        for line in reply.split(whereSeparator: \.isNewline).reversed() {
            let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_`>#-."))
            guard text.lowercased().hasPrefix(head) else { continue }
            let word = text.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
            // "done, all tests pass" is done; "done except the tests" isn't.
            if word.lowercased().hasPrefix("done"), word.dropFirst(4).first(where: { $0 != " " })?.isLetter != true { self = .done; return }
            guard word.lowercased().hasPrefix("blocked") else { return nil }
            let why = word.dropFirst("blocked".count).trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            self = .blocked(why.isEmpty ? "it gave no reason" : why)
            return
        }
        return nil
    }
}

extension SessionStore {
    func planRuns(on session: TerminalSession) -> Bool {
        sumiBrain.plan.tasks.contains { owns($0, session) && $0.status == .running }
    }

    /// An owner's turn moving the plan. A task is done, or blocked, when its owner says so; a turn
    /// of that task ending without a word goes to Sumi to judge. An error stops a task until the
    /// owner works again, and an exit fails it. Finished tasks start the ones waiting on them.
    func planSawStateChange(_ session: TerminalSession, from previous: AgentState) {
        guard session.kind.isAgent, !session.isSumi else { return }
        var plan = sumiBrain.plan
        let owned = plan.tasks.indices.filter { owns(plan.tasks[$0], session) }
        let running = owned.filter { plan.tasks[$0].status == .running }
        let news: String?
        let moved: Int
        switch session.state {
        case .working:
            for index in running { plan.tasks[index].ownerWorked = true }
            if let index = owned.first(where: { plan.tasks[$0].stoppedByError == true && plan.tasks[$0].status == .failed }) {
                plan.tasks[index].status = .running
                plan.tasks[index].stoppedByError = nil
                plan.tasks[index].ownerWorked = true
                plan.tasks[index].note = "went on after an error"
            }
            if plan != sumiBrain.plan { sumiBrain.plan = plan }
            return
        case .idle where previous == .working && session.runningSubagents.isEmpty:
            guard let index = running.first(where: { planResult(of: plan.tasks[$0], session) != nil })
                    ?? running.first(where: { turnWasFor(plan.tasks[$0], session) }) else { return }
            moved = index
            news = endTurn(&plan.tasks[index], session)
        case .failed(let reason):
            guard let index = running.first else { return }
            moved = index
            plan.tasks[index].status = .failed
            plan.tasks[index].stoppedByError = true
            plan.tasks[index].note = "failed: " + Self.clip(reason, 120)
            news = "\(plan.tasks[index].id) stopped on @\(session.label): \(reason). It goes on when @\(session.label) works again"
        case .exited:
            guard let index = running.first else { return }
            moved = index
            plan.tasks[index].status = .failed
            plan.tasks[index].note = "owner exited"
            news = "\(plan.tasks[index].id) failed: @\(session.label) exited"
        default:
            return
        }
        plan.tasks[moved].owner = session.label
        sumiBrain.plan = plan
        recordPlanTask(plan.tasks[moved])
        let started = advancePlan()
        let open = sumiBrain.plan.tasks.filter { $0.status != .done }.count
        let tail = open == 0 ? " · plan complete: wrap up with the user" : ""
        guard sumi != nil, let news else { return }
        addToSumiDigest(SumiEvent(label: "plan", kind: .plan(([news] + started).joined(separator: "; ") + tail)))
    }

    /// The owner's turn on `task` ended: what it said of it, as news for Sumi.
    private func endTurn(_ task: inout PlanTask, _ session: TerminalSession) -> String {
        let said = session.lastReply.map { Self.clip($0, 160) }
        switch planResult(of: task, session) {
        case .done:
            task.status = .done
            task.note = said.map { "finished: " + $0 }
            return "\(task.id) done (@\(session.label)" + (task.note.map { ", \($0)" } ?? "") + ")"
        case .blocked(let why):
            task.status = .blocked
            task.note = "blocked: " + Self.clip(why, 120)
            return "\(task.id) blocked on @\(session.label): \(Self.clip(why, 200))"
        case nil:
            return "\(task.id) still runs: @\(session.label) ended its turn without saying whether it is done"
                + (said.map { " (\($0))" } ?? "") + ". If it is, plan update \(task.id) status done; if not, send_message it what is missing"
        }
    }

    /// Its owner's word on `task` in the turn that just ended: the line the brief asks for, or a
    /// task_result when this is the one task it can mean.
    private func planResult(of task: PlanTask, _ session: TerminalSession) -> PlanResult? {
        if let line = PlanResult(session.lastReply, id: task.id) { return line }
        let running = sumiBrain.plan.tasks.filter { owns($0, session) && $0.status == .running }
        guard running.count == 1, turnWasFor(task, session) else { return nil }
        return session.turnLog.taskReport.map { PlanResult($0) }
    }

    /// The turn that just ended was about this task: not one that was running when the brief was
    /// still waiting, and not one the user began with a prompt of their own since.
    private func turnWasFor(_ task: PlanTask, _ session: TerminalSession) -> Bool {
        guard task.ownerWorked else { return false }
        guard let prompt = session.userPrompt, !prompt.contains("TASK \(task.id):") else { return true }
        guard let begun = task.begunAt, let asked = session.facts.prompt?.at else { return false }
        return asked <= begun
    }

    /// After a restart: what became of the tasks that were running, one phrase each for Sumi.
    func settlePlan() -> [String] {
        var plan = sumiBrain.plan
        var news: [String] = []
        for index in plan.tasks.indices where plan.tasks[index].status == .running {
            let task = plan.tasks[index]
            if let owner = sessions.first(where: { owns(task, $0) }) {
                news.append("plan task \(task.id) was running on @\(owner.label), which is \(owner.state.key) now")
            } else if task.ownerID == nil, task.folder != nil {
                plan.tasks[index].status = .todo
                news.append("plan task \(task.id)'s agent never started, so the task is ready again and starts with the plan's next change")
            } else {
                plan.tasks[index].status = .failed
                plan.tasks[index].note = "its agent didn't come back after a restart"
                news.append("plan task \(task.id) failed: its agent didn't come back")
            }
        }
        if plan != sumiBrain.plan { sumiBrain.plan = plan }
        return news
    }
}
