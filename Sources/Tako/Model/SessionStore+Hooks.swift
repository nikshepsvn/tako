import AppKit

/// Turning agent hook events and statusLine reports into session state.
extension SessionStore {
    /// Payloads can be large (PostToolUse carries whole tool output), so they're parsed on a
    /// serial background queue and applied on main in arrival order.
    private nonisolated static let parseQueue = DispatchQueue(label: "dev.tako.hook-parse", qos: .userInitiated)
    /// Usage has a queue of its own: `agy usage` starts a CLI that can take seconds, and on
    /// `parseQueue` every agent's hooks, "needs you" included, waited behind it.
    private nonisolated static let usageQueue = DispatchQueue(label: "dev.tako.usage", qos: .utility)
    /// Asks a CLI for a conversation's usage. Replaced in tests.
    nonisolated(unsafe) static var readUsage: (AgentAdapter, String, URL) -> CodexUsage.Reading? = { $0.usage(id: $1, root: $2) }

    private func parseOffMain(_ payload: String, then apply: @escaping @MainActor ([String: Any]) -> Void) {
        Self.parseQueue.async {
            nonisolated(unsafe) let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
            DispatchQueue.main.async {
                MainActor.assumeIsolated { apply(json ?? [:]) }
            }
        }
    }

    /// A hook event from `ht hook` (traced to its session by the kernel).
    func handleHook(source: String, session: TerminalSession, payload: String, sentAt: UInt64?) {
        let id = session.id.uuidString
        Self.parseQueue.async {
            nonisolated(unsafe) let json = Self.parseHook(source: source, sessionID: id, payload: Data(payload.utf8))
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self, weak session] in
                    guard let self, let session, self.sessions.contains(where: { $0 === session }) else { return }
                    self.applyHook(source: source, session: session, json: json, sentAt: sentAt)
                }
            }
        }
    }

    /// A hook event from the HTTP listener (authorized for `sessionID`); only the store update
    /// runs on main.
    nonisolated func receiveHook(source: String, sessionID: String, payload: Data, sentAt: UInt64) {
        Self.parseQueue.async {
            nonisolated(unsafe) let json = Self.parseHook(source: source, sessionID: sessionID, payload: payload)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self, let session = self.session(forEnvironmentID: sessionID) else { return }
                    if self.moveHeard(from: session, json: json, overBridge: CloudRegistry.contains(sessionID)) { return }
                    self.applyHook(source: source, session: session, json: json, sentAt: sentAt)
                }
            }
        }
    }

    /// Parses a hook payload, minus tool output Tako doesn't use, and logs one line for it.
    /// Runs on `parseQueue`.
    nonisolated private static func parseHook(source: String, sessionID: String, payload: Data) -> [String: Any] {
        var json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
        _ = dropUnusedToolOutput(&json)
        HookLog.append(source: source, sessionID: sessionID, json: json, bytes: payload.count)
        // Read here, off the main thread, so the stop is shown once with the right reset.
        if source == "claude", let record = LimitStop.record(forHook: json) { json["quota_limits"] = record }
        // So is a test run's output, which can be long. Empty: it was no test run. Always set, so
        // nothing a payload carries under this name is taken for it.
        json[testSummaryKey] = testSummary(json) ?? ""
        return json
    }

    /// Where `parseHook` leaves what `testSummary` said.
    private nonisolated static let testSummaryKey = "tako_test_summary"

    /// The line that says how a test run went, from the hook that reports its end; nil for any other.
    nonisolated private static func testSummary(_ json: [String: Any]) -> String? {
        let event = json["hook_event_name"] as? String
        guard event == "PostToolUse" || event == "PostToolUseFailure", json["tool_name"] as? String == "Bash",
              let command = (json["tool_input"] as? [String: Any])?["command"] as? String,
              TestCommand.matches(command) else { return nil }
        let response = json["tool_response"] as? [String: Any]
        // Sent to the background: it has only started, so there is no result yet.
        guard response?["backgroundTaskId"] == nil else { return nil }
        // Claude reports {stdout, stderr}; Codex the output as one string.
        let output = [response?["stdout"] as? String, response?["stderr"] as? String, json["tool_response"] as? String, json["error"] as? String]
            .compactMap { $0 }.joined(separator: "\n")
        return TestCommand.summary(from: output, passed: event == "PostToolUse")
    }

    /// PostToolUse carries the tool's whole output; only Bash's is read (test evidence).
    /// Returns whether anything was dropped.
    nonisolated static func dropUnusedToolOutput(_ json: inout [String: Any]) -> Bool {
        guard ["PostToolUse", "PostToolUseFailure"].contains(json["hook_event_name"] as? String ?? ""),
              json["tool_name"] as? String != "Bash", json["tool_response"] != nil else { return false }
        json["tool_response"] = nil
        return true
    }

    func applyHook(source: String, session: TerminalSession, json: [String: Any], sentAt: UInt64?) {
        // The wrapper, not Codex, reports its app-server before Codex is up: no hook has fired
        // yet as far as the trust and sign-in screens are concerned.
        if source == CodexAppServer.source { return attachCodexAppServer(session, json: json) }
        // Hook processes race each other to the socket; an event stamped before the newest one
        // already applied is stale and must not roll state back.
        if let sentAt {
            guard sentAt >= session.lastHookSentAt else { return }
            session.lastHookSentAt = sentAt
        }
        session.lastHookAt = Date()
        if !session.spec.isCloud, source == session.kind.rawValue { _ = moveHeard(from: session, json: json, overBridge: false) }
        // Before the agent's first edit, so the edit hook can check it against others' claims.
        registerClaimWorkspace(session)
        switch source {
        case "claude":
            handleAgentHook(session, json, source: "claude hook")
        case "codex":
            session.reportsTurnsByHook = true
            followCodexThread(session, json: json)
            noteModel(inHook: json, of: session)
            handleAgentHook(session, json, source: "codex hook")
        case "agy":
            // `ht hook agy` already turned agy's events into these names and fields (AgyHooks).
            session.reportsTurnsByHook = true
            noteModel(inHook: json, of: session)
            handleAgentHook(session, json, source: "agy hook")
            // agy's quota moves with each turn; it says so only when asked (`agy usage`).
            if json["hook_event_name"] as? String == "Stop" { refreshUsage(session) }
        case "codex-notify":
            session.recordAgentSessionId(json["thread-id"] as? String)
            refreshUsage(session)
            // Its hooks already reported the turn; notify stands in only when hooks are off.
            if session.reportsTurnsByHook { return }
            if let last = json["last-assistant-message"] as? String {
                session.lastReply = last
                session.summary = summarize(last)
                session.record(.done, summarize(last) ?? "Turn complete")
            }
            session.apply(.codexTurnComplete, source: "codex notify")
            checkpoint(session, phase: .end, prompt: "")
            refreshReview(session, turnEnded: true)
        default:
            break
        }
    }

    /// Claude Code's hooks, Codex's, which share their names and fields, and agy's in that shape.
    private func handleAgentHook(_ session: TerminalSession, _ json: [String: Any], source: String) {
        let event = json["hook_event_name"] as? String ?? ""
        let cwd = json["cwd"] as? String
        var question: PendingQuestion?
        /// Tako never saw this turn working, so no state change will close it.
        var stoppedUnseen = false
        noteTurnEnding(session, event: event, error: json["error"] as? String)
        // Only conversations with at least one prompt can be resumed.
        if ["UserPromptSubmit", "Stop", "PostToolUse"].contains(event) {
            session.recordAgentSessionId(json["session_id"] as? String)
        }
        // A tool running alongside the one held for approval (Claude runs read-only tools in
        // parallel, subagents run their own) says nothing about the dialog, which is still up.
        // So does the held call's own PreToolUse, which can arrive after its PermissionRequest.
        let toolEvent = ["PreToolUse", "PostToolUse", "PostToolUseFailure"].contains(event)
        let held = toolEvent && session.hasHookApproval ? session.heldToolCall : nil
        // Nor does the end of a call allowed a moment ago, while the next request is held.
        let allowedOneEnded = toolEvent && event != "PreToolUse" && session.finishAllowedCall(json)
        let parallelTool = held.map { allowedOneEnded || ($0.matches(json) ? event == "PreToolUse" : $0.runsAlongside(json)) } ?? false
        // A tool call moving on means a prompt held open was answered in the terminal itself.
        if !parallelTool, held != nil || ["PostToolUse", "PostToolUseFailure", "Stop", "StopFailure", "UserPromptSubmit"].contains(event) {
            // A turn ending or a new prompt means nothing in line is still waiting either.
            if ["Stop", "StopFailure", "UserPromptSubmit"].contains(event) { dropAllApprovals(for: session) } else { dropApproval(for: session) }
            if event == "Stop" || event == "UserPromptSubmit" { session.allowedToolCalls = [] }
            // Only when there is one: setting it redraws the agent's row, and most tool calls end
            // with nothing on it to change.
            if session.pendingQuestion != nil { session.pendingQuestion = nil }
        }

        if session.isSumi, event == "Stop" || event == "StopFailure" { sumiConsent.turnEnded() }

        switch event {
        case "UserPromptSubmit":
            session.forgetFailure()
            let prompt = json["prompt"] as? String
            // Another agent's message, or a wrapper the harness injected (a channel push, a task
            // notification), isn't the user's turn: no checkpoint, and the card keeps its summary.
            session.turnIsMessage = !(prompt.map(PromptOrigin.init) ?? .user).isUser
            let isOwn = prompt.map(isUsersOwnPrompt) ?? false
            // Sent with Return alone, it isn't theirs either: what stood there was the CLI's.
            let isUnspoken = isOwn && session.isSumi && session.tookNoWords()
            session.turnFromUser = isOwn && !isUnspoken
            session.userPrompt = session.turnFromUser ? prompt : nil
            if session.isSumi { sumiTurnStarted(prompt: isUnspoken ? nil : prompt) }
            notifier.turnStarted(session)
            session.lastReply = nil
            // A turn already opened before the hooks could report it isn't opened twice.
            if !session.turnIsMessage && !session.turnOpenedByGuess { checkpoint(session, phase: .start, prompt: prompt ?? "Turn") }
            session.turnOpenedByGuess = false
            if let prompt {
                endBackgroundJob(session, prompt: prompt)
                if session.turnIsMessage {
                    session.record(.message, summarize(PromptOrigin.describe(prompt)) ?? prompt)
                    session.facts.note(.prompt, summarize(PromptOrigin.describe(prompt), limit: 200) ?? prompt)
                } else {
                    session.summary = summarize(prompt).map { "› " + $0 }
                    session.record(.prompt, summarize(prompt, limit: 200) ?? prompt)
                }
            }
            if session.readyForReview { session.readyForReview = false }
            session.editedThisTurn = false
            if session.agentStatus != nil { session.agentStatus = nil }
            if let prompt { messagesSeen(in: prompt, by: session) }
        case "PreToolUse":
            // Claude's own wait for the reset can go on without a new prompt. A subagent still
            // running in the background says nothing about the turn that stopped.
            if json["agent_id"] as? String == nil { session.forgetFailure() }
            if let tool = json["tool_name"] as? String {
                session.delegatedReport.usedTool(tool)
                let input = json["tool_input"] as? [String: Any] ?? [:]
                let call = PendingToolCall(tool: tool, input: input, cwd: cwd, workspace: session.spec.workPath)
                let text = call.summary
                session.activity = text
                if !parallelTool {
                    session.pendingRequest = text
                    session.pendingCall = call
                    question = tool == "AskUserQuestion" ? PendingQuestion.parse(toolInput: input) : nil
                    if session.pendingQuestion != question { session.pendingQuestion = question }
                }
                let isEdit = ["Edit", "Write", "MultiEdit", "NotebookEdit", "apply_patch"].contains(tool)
                if isEdit { session.editedThisTurn = true }
                if tool != "Read" && tool != "Glob" && tool != "Grep" { session.record(isEdit ? .edit : .tool, text) }
            }
        case "PostToolUse", "PostToolUseFailure":
            recordTestEvidence(session, json, failed: event == "PostToolUseFailure")
            noteBackgroundJob(session, json)
        case "Stop":
            session.activity = nil
            stoppedUnseen = !session.turnLog.running && !appServerEndedTurn(of: session)
            if !session.turnIsMessage { checkpoint(session, phase: .end, prompt: "") }
            if let last = json["last_assistant_message"] as? String {
                session.lastReply = last
                session.summary = summarize(last)
                session.record(.done, summarize(last, limit: 200) ?? "Turn complete")
                if session.isSumi { sumiAnsweredUser(session) }
            } else {
                session.facts.note(.done, "")
            }
            refreshReview(session, turnEnded: true)
        case "StopFailure":
            session.activity = nil
            let failure = json["error"] as? String
            var reason = failureReason(type: failure, details: json["error_details"] as? String)
            if failure == "rate_limit", let stop = LimitStop.claude(
                record: json["quota_limits"] as? [String: Any], message: json["last_assistant_message"] as? String,
                limits: limits(for: session)) {
                session.limitStop = stop
                reason = stop.text()
            }
            session.signInNeeded = ["authentication_failed", "oauth_org_not_allowed"].contains(failure ?? "")
            session.record(.failure, reason)
            // With a turn running or owed, the change to failed closes it; failing twice the same way
            // is no change, and leaves the second one owed.
            stoppedUnseen = !session.turnLog.running && session.turnLog.owed.isEmpty
            session.apply(.claudeHook(event: event, notificationType: nil, message: reason), source: source)
            if stoppedUnseen || !session.turnLog.owed.isEmpty { turnStoppedUnseen(session) }
            return
        case "SessionStart":
            // A cleared conversation has nothing left to continue.
            if json["source"] as? String == "clear" { session.forgetFailure() }
        case "SessionEnd":
            session.activity = nil
            // /clear and resume end one conversation but keep the agent running; the process
            // poll decides when the agent really exited.
            return
        case "TaskCreated":
            if let id = json["task_id"] as? String {
                session.tasks.subjects[id] = json["task_subject"] as? String ?? "Task"
                if !session.tasks.order.contains(id) { session.tasks.order.append(id) }
            }
            return
        case "TaskCompleted":
            if let id = json["task_id"] as? String { session.tasks.completed.insert(id) }
            return
        case "SubagentStart":
            if let id = json["agent_id"] as? String {
                session.runningSubagents[id] = Subagent(type: json["agent_type"] as? String ?? "", startedAt: Date())
            }
            session.record(.note, "Started subagent \(json["agent_type"] as? String ?? "")")
            return
        case "SubagentStop":
            guard let id = json["agent_id"] as? String, session.runningSubagents.removeValue(forKey: id) != nil else { return }
            session.record(.note, "Subagent finished \(json["agent_type"] as? String ?? "")")
            // The last background subagent finishing after the turn ended is when the work is done.
            if session.runningSubagents.isEmpty, session.state == .idle {
                reportToSumi(session, from: .working)
                markFinished(session)
                delegatedTurnSettled(session)
                agentToolsStateChanged(session)
                onStatusChange?()
            }
            return
        case "Notification":
            // With a PermissionRequest hook waiting, its request is the precise one.
            if session.hasHookApproval { return }
        default:
            break
        }

        // Claude finished a turn, so it has gone on since. Codex's Stop also follows a failed turn.
        if event == "Stop", session.kind != .codex { session.forgetFailure() }
        // The held request keeps the session waiting on the user.
        if parallelTool { return }
        let notificationType = json["notification_type"] as? String
        let message = json["message"] as? String
        let detail = notificationType == "permission_prompt" ? (session.pendingRequest ?? message) : message
        let keepRequest = session.pendingRequest
        session.apply(.claudeHook(event: event, notificationType: notificationType, message: detail), source: source)
        if session.state.needsAttention { session.pendingRequest = keepRequest }
        if stoppedUnseen { turnStoppedUnseen(session) }
        // A state change away from the wait clears the question; this one is still being asked.
        if let question { session.pendingQuestion = question }
    }

    private func recordTestEvidence(_ session: TerminalSession, _ json: [String: Any], failed: Bool) {
        guard let summary = json[Self.testSummaryKey] as? String ?? Self.testSummary(json), !summary.isEmpty else { return }
        session.testEvidence = TestEvidence(passed: !failed, summary: summary, date: Date())
        session.record(.test, (failed ? "Tests failing: " : "Tests passed: ") + summary)
    }

    /// StopFailure's error type, in words. A plan limit is worded by `LimitStop` instead.
    private func failureReason(type: String?, details: String?) -> String {
        switch type {
        case "rate_limit": return "The server is limiting requests · try again shortly"
        case "overloaded": return "API overloaded · try again shortly"
        case "billing_error": return "Billing error · check your plan"
        case "authentication_failed", "oauth_org_not_allowed": return "Signed out · sign in to carry on"
        case "max_output_tokens": return "Hit the output token limit"
        case "server_error": return "API server error"
        default: return summarize(details ?? type ?? "") ?? "Turn ended with an error"
        }
    }

    /// Recomputes the diff and, after a turn, marks the agent ready for review when it changed files.
    func refreshReview(_ session: TerminalSession, turnEnded: Bool = false) {
        guard !session.spec.isCloud else { return }
        let path = session.spec.workPath, id = session.id.uuidString
        let target = WorkspaceStats.Target(session.spec)
        let turn = OwnChanges.Turn(ownFolder: session.spec.isWorktree, edited: session.editedThisTurn,
                                   fromMessage: session.turnIsMessage, checkpointed: AppSettings.checkpointsEnabled)
        // Behind the turn's closing checkpoint, which shares this queue.
        checkpointQueue(for: session).async {
            let stat = WorkspaceStats.shared.reading(target, fresh: true).diff
            let changed = turnEnded && OwnChanges.happened(in: turn, at: path, session: id)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    session.takeDiff(stat, changed: changed, turnEnded: turnEnded)
                }
            }
        }
    }

    // MARK: - statusLine

    func handleStatusLine(session: TerminalSession, payload: String) {
        parseOffMain(payload) { [weak self, weak session] json in
            guard let self, let session, !json.isEmpty else { return }
            self.applyStatusLine(session: session, json: json)
        }
    }

    func applyStatusLine(session: TerminalSession, json: [String: Any]) {
        var usage = session.usage
        usage.costUSD = (json["cost"] as? [String: Any])?["total_cost_usd"] as? Double
        usage.contextPercent = (json["context_window"] as? [String: Any])?["used_percentage"] as? Double
        let window = (json["context_window"] as? [String: Any])?["context_window_size"] as? Double
        usage.contextTokens = window.flatMap { size in usage.contextPercent.map { Int(size * $0 / 100) } }
        usage.model = (json["model"] as? [String: Any])?["display_name"] as? String
        usage.modelID = (json["model"] as? [String: Any])?["id"] as? String
        usage.effort = ((json["effort"] as? [String: Any])?["level"] as? String).map(ReasoningEffort.init(rawValue:))
        if let limits = json["rate_limits"] as? [String: Any] {
            func window(_ key: String) -> (Double?, Date?) {
                let entry = limits[key] as? [String: Any]
                let reset = (entry?["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
                return (entry?["used_percentage"] as? Double, reset)
            }
            let five = window("five_hour"), seven = window("seven_day")
            let parsed = RateLimits(fiveHourPercent: five.0, fiveHourResets: five.1, sevenDayPercent: seven.0, sevenDayResets: seven.1)
            usage.limits = parsed
            recordLimits(parsed.read(at: Date()), for: session)
        }
        setUsage(usage, of: session)
    }

    /// The word of the account `session` runs on, kept under that account and no other.
    func recordLimits(_ limits: RateLimits, for session: TerminalSession) {
        // A box's word stays on its own card: the account's limits steer the other agents.
        guard !session.spec.isCloud else { return }
        record(limits, of: AccountStore.shared.given(session.spec.account, kind: session.kind))
    }

    func record(_ reading: RateLimits, of account: AgentAccount) {
        var limits = reading
        // Each keeps the time it was read itself.
        if limits.scoped == nil { limits.scoped = accountLimits[account.key]?.scoped }
        guard limits.isNews(over: accountLimits[account.key]) else { return }
        accountLimits[account.key] = limits
        switch account.kind {
        case .claude: rateLimits = limits
        case .codex: codexRateLimits = limits
        case .agy: agyRateLimits = limits
        case .shell, .server, .browser: break
        }
        saveUsage()
        if usageOwners.isDue(account) { checkOwners(of: [account]) }
    }

    // MARK: - Usage from the session log

    /// Reads the turn's usage from the CLI (Codex's session log, `agy usage`), off the main thread.
    func refreshUsage(_ session: TerminalSession) {
        // A cloud agent's thread id comes from its box: never looked up on this Mac's disk.
        guard !session.spec.isCloud, let adapter = session.kind.adapter, let thread = session.spec.agentSessionId else { return }
        let root = AccountStore.shared.given(session.spec.account, kind: session.kind).homeDirectory
        Self.usageQueue.async {
            let reading = Self.readUsage(adapter, thread, root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self, weak session] in
                    guard let self, let session, let reading else { return }
                    self.applyCLIUsage(reading, to: session)
                }
            }
        }
    }

    private func applyCLIUsage(_ reading: CodexUsage.Reading, to session: TerminalSession) {
        var usage = session.usage
        usage.contextPercent = reading.contextPercent ?? usage.contextPercent
        let account = AccountStore.shared.given(session.spec.account, kind: session.kind)
        // Until its first turn on an account it was moved to, the log's last word is the old one's.
        if let limits = reading.limits, usageOwners.counts(logAt: reading.at, for: account) {
            usage.limits = limits
            recordLimits(limits.read(at: reading.at ?? Date()), for: session)
            // The log says the account is at its limit, not that this turn failed on it: the card
            // offers what to do, and the reply stays readable. The app-server says when a turn did.
            if reading.limitReached, session.limitStop == nil, session.state != .working {
                let stop = LimitStop.reached(limits) ?? LimitStop(scope: .unknown)
                session.limitStop = stop
                session.record(.failure, stop.text())
                if codexServers[session.id]?.followed.isEmpty ?? true { session.turnLog.correctLast(.limited, reason: stop.text()) }
            }
        }
        // The log names the last turn's model; the app-server also a change made since.
        if codexServers[session.id]?.followed.isEmpty ?? true, let model = reading.model { usage.runs(on: model, effort: reading.effort) }
        setUsage(usage, of: session)
    }
}
