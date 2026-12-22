import Foundation

/// How an agent says a task it was given ended (task_result). A turn ending says less: that may be
/// a question, a pause or the work done, and only the agent knows which.
struct TaskReport: Equatable {
    enum Status: String {
        case done, blocked, question
    }

    static let summaryLimit = 2000, testsLimit = 500

    let status: Status
    let summary: String
    /// The checks it ran and how they went, in its words.
    let tests: String?

    /// Reads a call's words, or says what is wrong with them. Too long is refused, never cut.
    static func read(status: String?, summary: String?, tests: String?) -> Result<TaskReport, PlanError> {
        guard let status = Status(rawValue: status ?? "") else { return .failure(PlanError("status must be done, blocked or question")) }
        let summary = clean(summary), tests = clean(tests)
        guard !summary.isEmpty else { return .failure(PlanError("summary is empty: say what you did, what blocks you, or what you need to know")) }
        for (name, text, limit) in [("summary", summary, summaryLimit), ("tests", tests, testsLimit)] where text.count > limit {
            return .failure(PlanError("not recorded: \(name) is \(text.count) characters and the limit is \(limit). Shorten it; your final reply can hold the rest"))
        }
        return .success(TaskReport(status: status, summary: summary, tests: tests.isEmpty ? nil : tests))
    }

    private static func clean(_ text: String?) -> String {
        sanitizeMessage(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Status, summary and tests, for another agent to read.
    var text: String { "\(status.rawValue). \(details)" }

    var details: String { summary + (tests.map { "\nTests: \($0)" } ?? "") }
}

extension SessionStore {
    /// Keeps `report` with the turn `session` is in; the turn's result carries it. A second call in
    /// the same turn replaces the first.
    func recordTaskReport(_ report: TaskReport, by session: TerminalSession) -> String {
        session.turnLog.report = report
        session.record(.note, "Task result: \(report.status.rawValue): \(summarize(report.summary) ?? "")")
        guard let parent = session.spec.delegatedBy, parent.reported != true else {
            return "recorded: \(report.status.rawValue). End your turn now; it counts from then"
        }
        let label = sessions.first { $0.id == parent.session }?.label ?? parent.label
        return "recorded: \(report.status.rawValue). End your turn now; @\(label) gets it then, with your final reply, branch and changed files"
    }
}
