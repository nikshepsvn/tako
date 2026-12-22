import Foundation

/// What the user did with each session that isn't part of how it is launched, kept beside
/// sessions.json so a restart, an update or a rollback doesn't lose it. A file of its own: an
/// older Tako rewriting sessions.json would drop fields it doesn't know.
struct RestartState: Codable, Equatable {
    /// The session on screen.
    var selected: UUID?
    /// By session id.
    var sessions: [String: SessionMarks] = [:]

    static func load(from url: URL) -> RestartState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url) else { return RestartState() }
        do {
            return try decoder.decode(RestartState.self, from: data)
        } catch {
            EventLog.record("error", "couldn't read \(url.lastPathComponent), so review marks, comments and unread marks start empty: \(error)")
            return RestartState()
        }
    }

    func write(to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(self).write(to: url, options: .atomic)
        } catch {
            EventLog.record("error", "couldn't save \(url.lastPathComponent): \(error)")
        }
    }
}

/// One session's marks. Fields at rest are nil, so the file holds only what there is to keep.
struct SessionMarks: Codable, Equatable {
    var readyForReview: Bool?
    var unread: Bool?
    var lastViewedAt: Date?
    var reviewComments: [SavedReviewComment]?
    /// Its turn was cut off by the quit (or the crash) and nobody has continued it since.
    var midTurn: Bool?

    @MainActor
    init(_ session: TerminalSession, midTurn: Bool) {
        readyForReview = session.readyForReview ? true : nil
        unread = session.unread ? true : nil
        // Whole seconds, as the file keeps them, so an unchanged session compares equal.
        lastViewedAt = Date(timeIntervalSince1970: session.lastViewedAt.timeIntervalSince1970.rounded(.down))
        reviewComments = session.reviewComments.isEmpty ? nil : session.reviewComments.map(SavedReviewComment.init)
        self.midTurn = midTurn ? true : nil
    }

    @MainActor
    func apply(to session: TerminalSession) {
        session.readyForReview = readyForReview == true
        session.unread = unread == true
        if let lastViewedAt { session.lastViewedAt = lastViewedAt }
        session.reviewComments = (reviewComments ?? []).map(\.comment)
    }
}

/// `ReviewComment` as saved; its id is only for the list on screen.
struct SavedReviewComment: Codable, Equatable {
    var path: String
    var line: Int
    var code: String
    var text: String
    var turn: Int?

    init(_ comment: ReviewComment) {
        path = comment.path
        line = comment.line
        code = comment.code
        text = comment.text
        turn = comment.turn
    }

    var comment: ReviewComment { ReviewComment(path: path, line: line, code: code, text: text, turn: turn) }
}
