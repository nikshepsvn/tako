import XCTest
@testable import Tako

/// A model or effort named by `ht new` or start_agent is checked before anything starts.
@MainActor
final class ModelCheckTests: XCTestCase {
    private let acme = ModelCatalog(kind: .codex, models: [
        .init(name: "acme-3", title: "Acme Three", efforts: [.medium, .high]),
        .init(name: "acme-2", title: "Acme Two", efforts: [.low]),
        .init(name: "acme-hidden", title: "Hidden", listed: false),
    ])

    private func refusal(_ catalog: ModelCatalog, _ model: String?, _ effort: String? = nil, current: String? = nil) -> String? {
        guard case .failure(let refusal) = catalog.check(model: model, effort: effort, current: current) else { return nil }
        return refusal.description
    }

    func testAGoodChoicePasses() throws {
        XCTAssertEqual(try acme.check(model: "acme-3", effort: "High").get(), ModelChoice(model: "acme-3", effort: .high))
        XCTAssertEqual(try ModelCatalog.claude.check(model: "claude-opus-4-6", effort: "max").get(), ModelChoice(model: "claude-opus-4-6", effort: .max))
        XCTAssertEqual(try ModelCatalog.claude.check(model: "opus[1m]", effort: nil).get(), ModelChoice(model: "opus[1m]"))
    }

    func testARefusalListsWhatThereIs() {
        XCTAssertEqual(refusal(acme, "acme-9"), "Codex has no model acme-9. Use one of: acme-3, acme-2.")
        XCTAssertNotNil(refusal(acme, "acme-hidden"))
        XCTAssertEqual(refusal(acme, "acme-2", "high"), "no effort level \"high\" on acme-2. Use one of: low.")
        XCTAssertEqual(refusal(acme, nil, "high", current: "acme-2"), "no effort level \"high\" on acme-2. Use one of: low.")
        XCTAssertEqual(refusal(acme, nil, "galactic"), "no effort level \"galactic\". Use one of: medium, high, low.")
        XCTAssertTrue(refusal(.claude, "gpt")?.contains("fable, opus, sonnet, haiku") == true)
        XCTAssertEqual(refusal(.claude, "claude-haiku-4-5", "low"), "claude-haiku-4-5 takes no effort level. Leave the effort out.")
        XCTAssertTrue(refusal(ModelCatalog(kind: .agy, models: [.init(name: "nova-1-high", title: "Nova")]), nil, "high")?.contains("nova-1-high") == true)
    }

    func testAnUnreadListRefusesOnlyWhatCouldBreakTheShell() throws {
        let unread = ModelCatalog.cloud(.codex)
        XCTAssertEqual(try unread.check(model: "acme-9", effort: "high").get(), ModelChoice(model: "acme-9", effort: .high))
        XCTAssertTrue(refusal(unread, "x; rm -rf ~")?.contains("cloud box") == true)
        XCTAssertNotNil(refusal(unread, nil, "$(whoami)"))
        XCTAssertNotNil(refusal(acme, "$(whoami)"))
    }

    // MARK: - Through the control socket

    private func ask(_ store: SessionStore, _ caller: CallerIdentity, model: String?, effort: String? = nil) -> ControlResponse? {
        var request = ControlRequest(cmd: .new)
        request.kind = "claude"
        request.text = "look around"
        request.cwd = "/tmp"
        request.worktree = false
        request.model = model
        request.effort = effort
        let replied = expectation(description: "reply")
        var response: ControlResponse?
        ControlHandler(store: store, caller: caller).handle(request) { response = $0; replied.fulfill() }
        wait(for: [replied], timeout: 5)
        return response
    }

    private func parentAndStore() -> (TerminalSession, SessionStore) {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/tmp")
        spec.options = AgentOptions(mode: .plan, model: "haiku")
        let parent = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in parent.terminate() }
        return (parent, SessionStore(previewSessions: [parent], previewLayout: .focus))
    }

    func testAWrongNameStartsNothingAndAsksNobody() {
        let (parent, store) = parentAndStore()
        store.confirmHandler = { _, _, _ in XCTFail("asked about an agent that can't start") }
        for caller in [CallerIdentity.external, .session(parent.id.uuidString)] {
            XCTAssertTrue(ask(store, caller, model: "nope")?.error?.contains("fable, opus, sonnet, haiku") == true)
        }
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testTheUserSeesTheModelAnAgentAsksForAndTheAgentItselfKeepsItsOwn() {
        let (parent, store) = parentAndStore()
        var shown = ""
        store.confirmHandler = { _, message, done in shown = message; done(false) }
        XCTAssertEqual(ask(store, .session(parent.id.uuidString), model: "opus", effort: "high")?.ok, false)
        XCTAssertTrue(shown.contains("Opus · High effort"), shown)
        XCTAssertEqual(parent.spec.options, AgentOptions(mode: .plan, model: "haiku"))
    }
}
