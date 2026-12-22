import XCTest
@testable import Tako

/// A store with @me and @api, both Claude agents in the same folder, for the agent tools' tests.
/// Stores are previews: no processes, and nothing written to the app's own support folder.
@MainActor
struct AgentToolFixture {
    let store: SessionStore
    let me: TerminalSession
    let api: TerminalSession

    init(folder: String = "/workspace/atlas", extra: [TerminalSession] = []) {
        me = Self.session("me", folder: folder)
        api = Self.session("api", folder: folder)
        store = SessionStore(previewSessions: [me, api] + extra, previewLayout: .grid)
        for session in [me, api] + extra { session.store = store }
    }

    static func session(_ label: String, _ kind: SessionKind = .claude, folder: String = "/workspace/atlas",
                        command: String? = nil, startedBy: UUID? = nil, state: AgentState = .idle) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: kind, cwd: folder, command: command)
        spec.startedBy = startedBy
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: state)
        return session
    }

    var handler: ControlHandler { ControlHandler(store: store, caller: .session(me.id.uuidString)) }

    /// The reply to `request`, waiting a moment for one that comes off the main thread.
    func reply(to request: ControlRequest, timeout: TimeInterval = 5) -> ControlResponse? {
        let box = ReplyBox()
        handler.handle(request, reply: box.add)
        let deadline = Date().addingTimeInterval(timeout)
        while box.all.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return box.all.first
    }
}

final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [ControlResponse] = []

    var all: [ControlResponse] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    func add(_ response: ControlResponse) {
        lock.lock()
        defer { lock.unlock() }
        replies.append(response)
    }
}
