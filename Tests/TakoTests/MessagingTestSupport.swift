import AppKit
import XCTest
@testable import Tako

/// A terminal whose screen a test scripts, and which remembers what was typed into it.
@MainActor
final class FakeSurface: NSView, SessionSurface {
    weak var events: TerminalSurfaceEvents?
    /// What the CLI draws; nil draws a Claude prompt holding whatever was typed and not submitted.
    var screen: String?
    private(set) var typed: [String] = []
    private(set) var returns = 0
    var unsent = ""

    func destroy() {}
    func sendText(_ text: String) { typed.append(text); unsent += text }
    func sendReturn() { returns += 1; unsent = "" }
    func pressKey(named raw: String) -> Bool { true }
    func readViewport() -> String { screen ?? "────\n❯ \(unsent)\n────" }
    func readText(lastLines lines: Int) -> String { readViewport() }
    func performBinding(_ action: String) {}
    func setOccluded(_ occluded: Bool) {}

    static let dialog = "Bash command\n  rm -rf build\nDo you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do\n"
}

/// A store of agents on fake terminals.
@MainActor
struct MessagingFixture {
    let store: SessionStore
    let sessions: [String: TerminalSession]

    init(_ agents: [(String, AgentState)], kind: SessionKind = .claude) {
        TerminalSessionFactory.surfaceOverride = { _ in FakeSurface() }
        defer { TerminalSessionFactory.surfaceOverride = nil }
        let made = agents.map { label, _ in
            TerminalSession(spec: LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas"), resume: false)
        }
        store = SessionStore(previewSessions: made, previewLayout: .grid)
        for (session, agent) in zip(made, agents) {
            session.store = store
            session.apply(.processStarted, source: "test", force: agent.1)
        }
        sessions = Dictionary(uniqueKeysWithValues: made.map { ($0.label, $0) })
    }

    subscript(_ label: String) -> TerminalSession { sessions[label]! }
    func surface(_ label: String) -> FakeSurface { sessions[label]!.surface as! FakeSurface }

    func send(_ text: String, to target: String, from sender: TerminalSession) -> Answer {
        var request = ControlRequest(cmd: .send)
        request.target = target
        request.text = text
        return handle(request, as: sender)
    }

    func wait(for target: String, as caller: TerminalSession) -> Answer {
        var request = ControlRequest(cmd: .wait)
        request.target = target
        return handle(request, as: caller)
    }

    func hook(_ event: String, _ session: TerminalSession, _ extra: [String: Any] = [:]) {
        store.applyHook(source: "claude", session: session, json: extra.merging(["hook_event_name": event]) { _, new in new }, sentAt: nil)
    }

    private func handle(_ request: ControlRequest, as caller: TerminalSession) -> Answer {
        let answer = Answer()
        ControlHandler(store: store, caller: .session(caller.id.uuidString)).handle(request) { answer.response = $0 }
        return answer
    }
}

final class Answer: @unchecked Sendable {
    var response: ControlResponse?
    var text: String? { response?.text }
    var error: String? { response?.error }
}

/// Lets the main queue run until `done`, or fails after `timeout` seconds.
@MainActor
func eventually(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                _ done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(timeout)
    while !done() {
        guard Date() < end else { return XCTFail("never happened: \(what)", file: file, line: line) }
        try await Task.sleep(for: .milliseconds(20))
    }
}
