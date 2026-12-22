import XCTest
@testable import Tako

/// The model an agent is really on: read from its CLI, shown as is, and kept by a relaunch.
@MainActor
final class ModelInUseTests: XCTestCase {
    private func agent(_ kind: SessionKind, _ options: AgentOptions? = nil) -> (TerminalSession, SessionStore) {
        var spec = LaunchSpec(label: "api", kind: kind, cwd: "/tmp")
        spec.options = options
        let session = TerminalSession(spec: spec, resume: false)
        addTeardownBlock { @MainActor in session.terminate() }
        return (session, SessionStore(previewSessions: [session], previewLayout: .focus))
    }

    // MARK: - What each CLI reports

    func testClaudesStatusLineSaysModelAndEffort() {
        let (session, store) = agent(.claude, AgentOptions(model: "opus", effort: .high))
        func line(_ id: String, _ name: String, effort: String?) {
            var json: [String: Any] = ["model": ["id": id, "display_name": name]]
            if let effort { json["effort"] = ["level": effort] }
            store.applyStatusLine(session: session, json: json)
        }
        line("claude-opus-5-6", "Opus 5.6", effort: "high")
        XCTAssertEqual(session.modelInUse, "Opus 5.6 · High effort")
        line("claude-haiku-4-5", "Haiku 4.5", effort: nil)
        XCTAssertEqual(session.modelInUse, "Haiku 4.5", "a model without effort shows none")
        XCTAssertEqual(session.spec.options?.model, "opus", "what it was launched with still shows beside it")
    }

    func testCodexsLogGivesTheNewestTurnsModel() throws {
        let log = #"""
        {"type":"turn_context","payload":{"model":"acme-2","effort":"low"}}
        {"type":"turn_context","payload":{"model":"acme-3","effort":"persistent"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":10},"model_context_window":100}}}
        """#
        let reading = try XCTUnwrap(CodexUsage.latest(in: log[...]))
        XCTAssertEqual(reading.model, "acme-3")
        XCTAssertEqual(reading.effort?.rawValue, "persistent")
        let last = try XCTUnwrap(log.split(separator: "\n").last)
        XCTAssertNil(try XCTUnwrap(CodexUsage.latest(in: last)).model, "a turn longer than the text read says nothing")
    }

    func testCodexsServerSaysWhenItChanges() {
        let changed = #"{"method":"thread/settings/updated","params":{"threadId":"t-1","threadSettings":{"model":"acme-3","effort":"high"}}}"#
        guard case .settings(let thread, let settings) = CodexAppServer.parse(Data(changed.utf8)) else { return XCTFail("settings") }
        XCTAssertEqual(thread, "t-1")
        XCTAssertEqual(settings.model, "acme-3")
        XCTAssertEqual(settings.effort, .high)
        let resumed = CodexAppServer.settings(inResumeReply: Data(#"{"id":1,"result":{"model":"acme-2","reasoningEffort":null}}"#.utf8))
        XCTAssertEqual(resumed?.model, "acme-2")
        XCTAssertNil(resumed?.effort)
        XCTAssertNil(CodexAppServer.settings(inResumeReply: Data(#"{"id":1,"result":{}}"#.utf8)))
    }

    func testAHookNamesTheAgentsModelAndNeverASubagents() {
        let (session, store) = agent(.codex)
        store.noteModel(inHook: ["model": "acme-3"], of: session)
        XCTAssertEqual(session.usage.modelID, "acme-3")
        store.noteModel(inHook: ["model": "acme-mini", "agent_id": "a1"], of: session)
        XCTAssertEqual(session.usage.modelID, "acme-3")
        let hook: [String: Any] = ["hookEventName": "SessionStart", "conversationId": "c", "rootConversationId": "c", "modelName": "nova-1-high"]
        XCTAssertEqual(AgyHooks.translate(hook)?["model"] as? String, "nova-1-high")
    }

    func testAnotherModelDropsWhatWasKnownOfTheLast() {
        var usage = UsageSnapshot(model: "Acme Two", modelID: "acme-2", effort: .high)
        usage.runs(on: "acme-2")
        XCTAssertEqual(usage.effort, .high)
        usage.runs(on: "acme-3")
        XCTAssertNil(usage.effort)
        XCTAssertNil(usage.model)
    }

    // MARK: - A relaunch stays on it

    private func following(_ options: AgentOptions, _ id: String, effort: ReasoningEffort? = nil, _ kind: SessionKind = .claude) -> AgentOptions {
        options.following(UsageSnapshot(modelID: id, effort: effort), kind: kind)
    }

    func testAnAliasStaysWhileItsFamilyRuns() {
        XCTAssertEqual(following(AgentOptions(model: "opus"), "claude-opus-5-6").model, "opus")
        XCTAssertEqual(following(AgentOptions(model: "opus[1m]"), "claude-opus-5-6[1m]").model, "opus[1m]")
        XCTAssertEqual(following(AgentOptions(model: "haiku"), "claude-sonnet-5-6").model, "haiku", "it plans with Sonnet")
        XCTAssertEqual(following(AgentOptions(model: "opusplan"), "claude-sonnet-5-6").model, "opusplan")
        XCTAssertEqual(following(AgentOptions(model: "claude-haiku-4-5"), "claude-haiku-4-5-20251001").model, "claude-haiku-4-5")
    }

    func testASwitchIsFollowedAndTheModeIsNot() {
        let launched = AgentOptions(mode: .plan, model: "opus", effort: .high)
        XCTAssertEqual(following(launched, "claude-sonnet-5-6", effort: .low),
                       AgentOptions(mode: .plan, model: "claude-sonnet-5-6", effort: .low))
        XCTAssertEqual(following(AgentOptions(model: "acme-2"), "acme-3", .codex).model, "acme-3")
        XCTAssertEqual(following(AgentOptions(model: "acme-2"), "acme; rm -rf ~", .codex).model, "acme-2", "never typed into a shell")
    }

    func testAnAgentOnTheDefaultStaysOnTheDefault() {
        XCTAssertEqual(following(AgentOptions(mode: .plan), "claude-sonnet-5-6", effort: .low), AgentOptions(mode: .plan))
        let (session, store) = agent(.codex)
        store.noteModel(inHook: ["model": "acme-3"], of: session)
        XCTAssertNil(session.relaunchSpec.options)
    }

    func testTheSavedSessionFollowsASwitch() {
        let (session, store) = agent(.codex, AgentOptions(model: "acme-2", effort: .high))
        store.noteModel(inHook: ["model": "acme-3"], of: session)
        XCTAssertEqual(store.knownSpecs.first?.options?.model, "acme-3")
        XCTAssertEqual(session.spec.options?.model, "acme-2")
    }
}
