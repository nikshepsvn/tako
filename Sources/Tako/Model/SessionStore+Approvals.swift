import AppKit

/// PermissionRequest hooks held open until the user decides, answered through the CLI's own
/// decision API (no keystrokes). Prompts without a waiting hook fall back to pressing the
/// dialog's numbered option.
extension SessionStore {
    /// Returns the request's id when it is held or in line, nil when it was settled at once.
    @discardableResult
    func registerApproval(for session: TerminalSession, source: String, payload: String, reply: @escaping ControlServer.Reply) -> UUID? {
        let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
        let tool = json["tool_name"] as? String ?? "tool"
        if session.isSumi, Self.sumiTools.contains(tool) {
            let approval = PendingApproval(source: source, toolName: tool, summary: tool, suggestions: nil, reply: reply)
            reply(ControlResponse.success(text: decisionJSON(approval, .approve, reason: nil)))
            return nil
        }
        // Behind its app-server, Codex asks there next about a command, and Tako answers that
        // request in kind. Other tools (MCP calls) still go through the hook.
        if source == "codex", tool == "Bash", approvesOverAppServer(session, thread: json["session_id"] as? String) {
            reply(ControlResponse.success())
            return nil
        }
        let input = json["tool_input"] as? [String: Any] ?? [:]
        let summary = AgentText.describeTool(name: tool, input: input, cwd: json["cwd"] as? String)
        let approval = PendingApproval(source: source, toolName: tool, summary: summary,
                                       request: RequestDetail.guarded(tool: tool, input: input, workspace: session.spec.workPath),
                                       unnamed: RequestDetail.unnamed(tool: tool, input: input),
                                       suggestions: json["permission_suggestions"], reply: reply)
        if approvesInPhoneMode(session, approval) {
            allowForPhoneMode(session, approval)
            return nil
        }
        // One held at a time; a second waits its turn instead of pushing the first out of Tako,
        // and a third doesn't slip in front of it in the moment between two.
        if approvals[session.id] != nil || queuedApprovals[session.id]?.isEmpty == false {
            queuedApprovals[session.id, default: []].append((approval, json))
            session.approvalPlace = (session.approvalPlace ?? ApprovalPlace()).joined()
            session.record(.approval, "Also asked to run \(summary) (next in line)")
            let id = approval.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 540) { [weak self] in
                guard let self, let expired = self.removeQueuedApproval(id, for: session) else { return }
                // Never shown, so never answered: leave a trace of it rather than nothing.
                self.logApproval(session, expired, outcome: "expired")
                session.record(.approval, "Request expired while in line: \(expired.summary)")
            }
            return id
        }
        session.approvalPlace = ApprovalPlace()
        hold(approval, json: json, for: session)
        return approval.id
    }

    private func allowForPhoneMode(_ session: TerminalSession, _ approval: PendingApproval) {
        approval.reply(ControlResponse.success(text: decisionJSON(approval, .approve, reason: nil)))
        logApproval(session, approval, outcome: "phone-mode")
        session.record(.approval, "Allowed \(approval.summary) (Phone Mode)")
    }

    /// Lets go of a request in line, with no decision.
    private func removeQueuedApproval(_ id: UUID, for session: TerminalSession) -> PendingApproval? {
        guard var queue = queuedApprovals[session.id], let index = queue.firstIndex(where: { $0.approval.id == id }) else { return nil }
        let removed = queue.remove(at: index).approval
        removed.reply(ControlResponse.success())
        queuedApprovals[session.id] = queue.isEmpty ? nil : queue
        session.approvalPlace?.total -= 1
        return removed
    }

    /// One request was answered in the agent's own terminal, whether it is held or still in line.
    func approvalSettledInTerminal(_ id: UUID, for session: TerminalSession) {
        if approvals[session.id]?.id == id { dropApproval(for: session) } else { _ = removeQueuedApproval(id, for: session) }
    }

    /// Codex says why it asks in `description`. Claude's is the agent's own caption for the
    /// command, and on any other tool it is an argument like the rest.
    private static func statedReason(_ source: String, tool: String, input: [String: Any]) -> String? {
        guard source == "codex" || source == CodexAppServer.source, ["Bash", "Edit"].contains(tool) else { return nil }
        return input["description"] as? String
    }

    private func hold(_ approval: PendingApproval, json: [String: Any], for session: TerminalSession) {
        let tool = approval.toolName
        let summary = approval.summary
        let input = json["tool_input"] as? [String: Any] ?? [:]
        approvals[session.id] = approval
        session.hasHookApproval = true
        session.expiredRequest = ExpiredRequest.reduce(session.expiredRequest, .held)
        session.heldToolCall = HeldToolCall(json: json)
        // Plan mode ends by asking to exit it; the plan is the request.
        session.pendingPlan = tool == "ExitPlanMode" ? (json["tool_input"] as? [String: Any])?["plan"] as? String : nil
        session.pendingRequest = summary
        session.pendingCall = PendingToolCall(tool: tool, input: input, cwd: json["cwd"] as? String, workspace: session.spec.workPath,
                                              statedReason: Self.statedReason(approval.source, tool: tool, input: input))
        // Nil for anything else: a question answered just before must not stand in for this request.
        session.pendingQuestion = tool == "AskUserQuestion" ? PendingQuestion.parse(toolInput: input) : nil
        session.record(.approval, "Asked to run \(summary)")
        session.apply(.claudeHook(event: "Notification", notificationType: "permission_prompt", message: summary),
                      source: "permission hook", force: .needsInput(summary))
        // Sumi was told instead; the user gets this banner if it doesn't answer.
        if session.delegation?.toldAt == nil {
            postApprovalBanner(session)
        }
        // Leave headroom under the hook's 600 s timeout so the CLI's own prompt takes over cleanly.
        // Counted from when the hook started: one that waited in line has less left.
        let id = approval.id
        let left = max(5, 540 - Date().timeIntervalSince(approval.createdAt))
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self, weak session] in
            guard let self, let session, self.approvals[session.id]?.id == id else { return }
            self.expire(approval, for: session)
        }
    }

    /// Answers whatever `session` is waiting on: a held hook if there is one, else its dialog.
    func answer(_ session: TerminalSession, _ answer: PromptAnswer, reason: String? = nil) -> Result<String, TerminalSession.PromptError> {
        guard let approval = approvals.removeValue(forKey: session.id) else {
            return session.answerPromptByKeys(answer)
        }
        session.hasHookApproval = false
        if answer != .deny, let call = session.heldToolCall { session.allowedToolCalls = session.allowedToolCalls.suffix(7) + [call] }
        session.heldToolCall = nil
        session.pendingPlan = nil
        session.expiredRequest = ExpiredRequest.reduce(session.expiredRequest, .answered)
        learnAnswer(session, approval: approval, answer: answer)
        approval.reply(ControlResponse.success(text: decisionJSON(approval, answer, reason: reason)))
        logApproval(session, approval, outcome: answer == .deny ? "denied" : answer == .always ? "always" : "approved")
        session.record(.approval, answer == .deny ? "Denied \(approval.summary)" : answer == .always ? "Always allowed \(approval.summary)" : "Allowed \(approval.summary)")
        session.apply(.userSubmitted, source: "approval", force: .working)
        notifier.clearApproval(session: session)
        holdNextApproval(for: session)
        return .success(answer == .deny ? "denied" : "approved")
    }

    /// Answers a single-select question by picking its option in the CLI's own list. A held
    /// permission hook is released first so the CLI's list is the thing on screen; the keys follow
    /// once it has drawn.
    func answerQuestion(_ session: TerminalSession, option index: Int, completion: @escaping (Result<String, TerminalSession.PromptError>) -> Void) {
        guard approvals[session.id] != nil else { return completion(session.answerQuestionByKeys(option: index)) }
        dropApproval(for: session)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak session] in
            guard let session else { return }
            completion(session.answerQuestionByKeys(option: index))
        }
    }

    /// Time ran out on a held request: it is released like any other, and marked expired so the
    /// card and the inspector say so instead of quietly losing it.
    private func expire(_ approval: PendingApproval, for session: TerminalSession) {
        dropApproval(for: session, outcome: "expired")
        session.expiredRequest = ExpiredRequest.reduce(session.expiredRequest, .expired(summary: approval.summary, at: Date()))
        session.record(.approval, "Request expired unanswered: \(approval.summary)")
    }

    /// Releases a held hook with no decision, so the CLI's own prompt (or its outcome) stands.
    /// The next request in line, if any, is held once the CLI has moved on from this one.
    func dropApproval(for session: TerminalSession, outcome: String = "released") {
        guard let approval = approvals.removeValue(forKey: session.id) else { return }
        session.hasHookApproval = false
        session.heldToolCall = nil
        session.pendingPlan = nil
        approval.reply(ControlResponse.success())
        logApproval(session, approval, outcome: outcome)
        notifier.clearApproval(session: session)
        holdNextApproval(for: session)
    }

    /// Releases every request held or in line: the agent is restarting or closing.
    func dropAllApprovals(for session: TerminalSession) {
        queuedApprovals.removeValue(forKey: session.id)?.forEach { $0.approval.reply(ControlResponse.success()) }
        dropApproval(for: session)
        if session.approvalPlace != nil { session.approvalPlace = nil }
    }

    /// How each held request ended and how long it waited, in events.jsonl: the record of
    /// what was approved on the user's behalf outlives the hook log.
    private func logApproval(_ session: TerminalSession, _ approval: PendingApproval, outcome: String) {
        let waited = (Date().timeIntervalSince(approval.createdAt) * 10).rounded() / 10
        var fields: [String: Any] = ["tool": approval.toolName, "outcome": outcome, "waited_s": waited]
        // Answered by Tako as the user always does there: the briefing counts these apart.
        if sumiBrain.sumiAnswering { fields["by"] = "auto" }
        EventLog.record("approval", session: session.label, "\(outcome): \(approval.summary)", fields: fields)
    }

    /// After a beat, so keys meant for the dialog just released land there first.
    private func holdNextApproval(for session: TerminalSession) {
        guard queuedApprovals[session.id]?.isEmpty == false else {
            if session.approvalPlace != nil { session.approvalPlace = nil }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak session] in
            guard let self, let session, self.approvals[session.id] == nil,
                  var queue = self.queuedApprovals[session.id], !queue.isEmpty else { return }
            let next = queue.removeFirst()
            self.queuedApprovals[session.id] = queue.isEmpty ? nil : queue
            session.approvalPlace?.index += 1
            // Phone Mode may have come on while it waited in line.
            if self.approvesInPhoneMode(session, next.approval) {
                self.allowForPhoneMode(session, next.approval)
                self.holdNextApproval(for: session)
            } else {
                self.hold(next.approval, json: next.json, for: session)
            }
        }
    }

    /// The one banner for the request `session` is held on.
    func postApprovalBanner(_ session: TerminalSession) {
        guard let approval = approvals[session.id] else { return }
        notifier.postApproval(session: session, id: approval.id, tool: approval.toolName,
                              request: session.pendingDetail ?? RequestDetail(summary: approval.summary))
    }

    func alwaysRuleText(for session: TerminalSession) -> String? {
        approvals[session.id].flatMap(alwaysRuleText)
    }

    private func alwaysRuleText(_ approval: PendingApproval) -> String? {
        guard let suggestions = approval.suggestions as? [[String: Any]] else { return nil }
        for suggestion in suggestions where suggestion["type"] as? String == "addRules" {
            if let rule = (suggestion["rules"] as? [[String: Any]])?.first, let tool = rule["toolName"] as? String {
                let content = rule["ruleContent"] as? String
                return content.map { "\(tool)(\($0))" } ?? tool
            }
        }
        return nil
    }

    /// What "always" sends back with the yes. Claude persists the rules it suggested, and Codex's
    /// app-server takes the decision it offered for "always"; Codex's hook rejects permission updates.
    private func lastingUpdates(_ approval: PendingApproval) -> [[String: Any]] {
        guard approval.source == "claude" || approval.source == CodexAppServer.source else { return [] }
        return approval.suggestions as? [[String: Any]] ?? []
    }

    /// Everything answering `session` with "always" goes on allowing: what the reply to its hook
    /// carries or, once that is let go, the option its own dialog would get.
    func alwaysAllows(_ session: TerminalSession) -> [String] {
        if let approval = approvals[session.id] { return LastingGrant.describe(lastingUpdates(approval)) }
        return PromptScreen.alwaysOption(session.surface.readViewport(), kind: session.kind).map { [$0] } ?? []
    }

    private func decisionJSON(_ approval: PendingApproval, _ answer: PromptAnswer, reason: String?) -> String {
        var decision: [String: Any]
        switch answer {
        case .approve:
            decision = ["behavior": "allow"]
        case .always:
            decision = ["behavior": "allow"]
            let updates = lastingUpdates(approval)
            if !updates.isEmpty { decision["updatedPermissions"] = updates }
        case .deny:
            decision = ["behavior": "deny", "message": reason.map(sanitizeMessage) ?? "The user denied this in Tako."]
        }
        let output: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
        let data = (try? JSONSerialization.data(withJSONObject: output)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

extension ApprovalPlace {
    /// The same place, with one more request in line.
    func joined() -> ApprovalPlace { ApprovalPlace(index: index, total: total + 1) }
}

extension TerminalSession {
    /// A tool hook reported the end of a call the user allowed from Tako: true once for each.
    func finishAllowedCall(_ json: [String: Any]) -> Bool {
        guard json["tool_name"] is String, let index = allowedToolCalls.firstIndex(where: { $0.matches(json) }) else { return false }
        allowedToolCalls.remove(at: index)
        return true
    }
}

/// The tool call a held PermissionRequest hook asks about. Claude runs read-only tools alongside
/// the one waiting for approval, so only this call's own PostToolUse means it moved on.
struct HeldToolCall {
    let name: String
    let toolUseID: String?
    let input: NSDictionary
    /// The subagent that asked; nil for the main agent.
    let agentID: String?

    init(json: [String: Any]) {
        name = json["tool_name"] as? String ?? ""
        toolUseID = json["tool_use_id"] as? String
        input = NSDictionary(dictionary: json["tool_input"] as? [String: Any] ?? [:])
        agentID = json["agent_id"] as? String
    }

    /// Whether a tool hook payload reports this call: by tool_use_id when both carry one, else by
    /// tool name and input. The permission flow can add to the input (AskUserQuestion's answers),
    /// so every key held must be there unchanged; extra keys are fine. A payload naming no tool
    /// can't be told apart, so it counts.
    func matches(_ json: [String: Any]) -> Bool {
        if let toolUseID, let other = json["tool_use_id"] as? String { return toolUseID == other }
        guard let tool = json["tool_name"] as? String else { return true }
        let other = NSDictionary(dictionary: json["tool_input"] as? [String: Any] ?? [:])
        return tool == name && input.allSatisfy { key, value in (value as AnyObject).isEqual(other[key]) }
    }

    /// Whether another tool call can run while this one waits: a read-only tool Claude runs in
    /// parallel, or any tool from a different agent. Anything else from the same agent means this
    /// call was settled (allowed, denied or answered) and the agent moved on.
    func runsAlongside(_ json: [String: Any]) -> Bool {
        if json["agent_id"] as? String != agentID { return true }
        guard let tool = json["tool_name"] as? String else { return false }
        return Self.readOnlyTools.contains(tool) || ClaudeAdapter.browserReadOnlyTools.contains { "mcp__browser__" + $0 == tool }
    }

    private static let readOnlyTools: Set = [
        "Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "NotebookRead", "TodoRead", "TodoWrite", "ToolSearch",
    ]
}
