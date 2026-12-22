import Foundation

/// What Tako tells one pane while its agent starts: what is going on now (one line, replaced as it
/// changes) and notes that stay. A start begins at the click, before the pane's attach loop has
/// asked for anything, so until its first request names itself both are kept here.
@MainActor
final class PaneFeed {
    let sessionID: String
    let project: String
    private let directory: URL
    private var nonce: String?
    private var step: String?
    private var waiting: [String] = []
    private var written = 0

    init(sessionID: String, project: String, directory: URL, nonce: String? = nil) {
        (self.sessionID, self.project, self.directory, self.nonce) = (sessionID, project, directory, nonce)
    }

    /// The pane's request has arrived: it reads files named after it from now on.
    func open(_ nonce: String) {
        self.nonce = nonce
        step.map(show)
        waiting.forEach(note)
        waiting = []
    }

    func show(_ text: String) {
        step = text
        guard let nonce else { return }
        write(text, to: "\(sessionID).step.\(nonce)")
    }

    func note(_ text: String) {
        guard let nonce else { return waiting.append(text) }
        written += 1
        write(text, to: "\(sessionID).note.\(nonce).\(written)")
    }

    private func write(_ text: String, to name: String) {
        try? text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}

/// A start that began at the click, for the pane's first request to pick up.
struct EarlyStart {
    /// A pane that asks later than this wants to know how things are now.
    static let goodFor: TimeInterval = 120

    var ask: BoxManager.Ask
    var begun: Date
    var feed: PaneFeed
    var task: Task<String, Error>

    /// Only the launch's own first request, asking for what was agreed to at the click.
    func answers(_ ask: BoxManager.Ask, nonce: String, now: Date = Date()) -> Bool {
        ask == self.ask && nonce.hasSuffix("-1") && now.timeIntervalSince(begun) < Self.goodFor
    }
}
