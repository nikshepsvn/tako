import Foundation

/// What a banner says about a held request, and which answers it may offer. Allow is offered only
/// when the banner holds all of the request; otherwise it says it doesn't, and offers to open it.
struct ApprovalBanner: Equatable {
    enum Answers: Equatable {
        case allowOrDeny
        /// Too long to show: read it in Tako, or deny it from here.
        case readOrDeny
        /// A question or a plan has no yes or no: the banner opens it.
        case open
    }

    let title: String
    let subtitle: String
    let body: String
    let answers: Answers

    /// What a banner shows without being opened up, measured in characters: macOS cuts the rest
    /// without a mark. On the small side on purpose.
    static let rows = 3, columns = 40
    static let partial = "Not all of it fits here. Click to read it."

    init(label: String, tool: String, request: RequestDetail, question: PendingQuestion?, plan: String?) {
        if tool == "AskUserQuestion" {
            title = "@\(label) has a question"
            subtitle = ""
            body = question?.items.first.map { item in
                ([item.question] + item.options.enumerated().map { "\($0 + 1). \($1.label)" }).joined(separator: "\n")
            } ?? "Open its terminal to answer."
            answers = .open
        } else if tool == "ExitPlanMode" {
            title = "@\(label) has a plan ready"
            subtitle = ""
            body = RequestDetail(summary: plan ?? "Open it to read the plan.").preview(rows: Self.rows, columns: Self.columns).lines.joined(separator: "\n")
            answers = .open
        } else {
            title = "@\(label) wants to run"
            // The warning takes a row of its own.
            let shown = request.preview(rows: request.risk == nil ? Self.rows : Self.rows - 1, columns: Self.columns)
            body = shown.lines.joined(separator: "\n")
            let risk = request.risk.map { "Careful: " + $0 }
            subtitle = shown.isWhole ? risk ?? "" : risk.map { $0 + ". Not all shown." } ?? Self.partial
            answers = shown.isWhole && request.isComplete ? .allowOrDeny : .readOrDeny
        }
    }
}
