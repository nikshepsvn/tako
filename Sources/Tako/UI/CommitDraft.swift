import Foundation

/// The commit message being written, and what happens when the agent's draft of it comes in
/// late: it never replaces words the user typed.
struct CommitDraft: Equatable {
    var message = ""
    /// A draft that arrived after the user had started writing, theirs to take or leave.
    private(set) var offered: String?
    private var applied: String?

    var trimmed: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    mutating func receive(_ draft: String) {
        if trimmed.isEmpty || message == applied { use(draft) } else { offered = draft }
    }

    mutating func useOffered() {
        if let offered { use(offered) }
    }

    private mutating func use(_ draft: String) {
        message = draft
        applied = draft
        offered = nil
    }
}
