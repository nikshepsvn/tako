import Foundation

/// Codex sessions behind their own app-server (see `CodexAppServer`): approvals arrive as
/// JSON-RPC requests and are answered the same way, never with keystrokes. A Codex without one
/// keeps the PermissionRequest hook, and prompts without either fall back to keys.
extension SessionStore {
    /// The wrapper's report that this session's Codex is up behind an app-server: its loopback
    /// URL and the file holding the capability token.
    func attachCodexAppServer(_ session: TerminalSession, json: [String: Any]) {
        guard session.kind == .codex, let url = (json["url"] as? String).flatMap(URL.init(string:)),
              url.scheme == "ws", url.host == "127.0.0.1", url.port != nil,
              let tokenFile = json["token_file"] as? String,
              let token = try? String(contentsOfFile: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return }
        codexServers.removeValue(forKey: session.id)?.close()
        let server = CodexAppServer(url: url, token: token)
        server.onApproval = { [weak self, weak session, weak server] approval in
            guard let self, let session, let server else { return }
            self.registerCodexApproval(approval, for: session, server: server)
        }
        server.onResolved = { [weak self, weak session] id in
            guard let self, let session,
                  let approval = self.codexHeldRequests[session.id]?.first(where: { $0.request == id })?.approval else { return }
            self.codexHeldRequests[session.id]?.removeAll { $0.request == id }
            // Answered in the terminal: Tako's copy of the dialog goes, held or in line.
            self.approvalSettledInTerminal(approval, for: session)
        }
        server.onLimits = { [weak self, weak session] limits, isUpdate in
            guard let self, let session else { return }
            let whole = isUpdate ? limits.filling(from: self.limits(for: session)) : limits
            self.recordLimits(whole.read(at: Date()), for: session)
        }
        server.onTurnFailed = { [weak self, weak session] kind, message in
            guard let self, let session else { return }
            self.codexTurnFailed(session, kind: kind, message: message)
        }
        server.onSettings = { [weak self, weak session] settings in
            guard let self, let session else { return }
            var usage = session.usage
            usage.runs(on: settings.model)
            // Settings are the whole truth: no level here means the model's own default.
            usage.effort = settings.effort
            self.setUsage(usage, of: session)
        }
        server.onClose = { [weak self, weak session, weak server] in
            guard let self, let session, let server else { return }
            // Already out of the table when a new server is taking its place.
            let current = self.codexServers[session.id]
            guard current == nil || current === server else { return }
            self.codexServers[session.id] = nil
            self.releaseCodexApprovals(for: session)
        }
        codexServers[session.id] = server
        server.connect()
        session.record(.note, "Codex approvals come from its app-server")
    }

    /// A turn Codex says failed. Its hooks report only that the turn ended, so a limit or a lost
    /// sign-in would otherwise look like an agent that finished.
    func codexTurnFailed(_ session: TerminalSession, kind: String?, message: String) {
        let reason: String
        var status = TurnResult.Status.failed
        switch kind {
        case "usageLimitExceeded":
            var stop = LimitStop.reached(limits(for: session)) ?? LimitStop(scope: .unknown)
            stop.words = message.isEmpty ? nil : message
            session.limitStop = stop
            reason = stop.text()
            status = .limited
        case "unauthorized":
            session.signInNeeded = true
            reason = "Signed out · sign in to carry on"
        default:
            reason = summarize(message) ?? "Turn ended with an error"
        }
        session.record(.failure, reason)
        // Its Stop hook may have come first, and that turn was taken as finished.
        let seen = session.turnLog.running || !session.turnLog.owed.isEmpty
        let corrected = !seen && session.turnLog.correctLast(status, reason: reason)
        if corrected { delegatedTurnCorrected(session) } else { session.turnLog.ending = (status, reason) }
        session.apply(.processStarted, source: TerminalSession.codexFailure, force: .failed(reason))
        // A turn Tako never saw, or one that failed the same way as the last, changed no state.
        if !corrected, !seen || !session.turnLog.owed.isEmpty { turnStoppedUnseen(session) }
    }

    /// Whether the app-server already said how the turn a Stop hook is about ended.
    func appServerEndedTurn(of session: TerminalSession) -> Bool {
        guard case .failed = session.state, session.stateSource == TerminalSession.codexFailure else { return false }
        return session.turnLog.owed.isEmpty
    }

    /// The connection those requests came over is gone, so no answer from Tako can reach Codex: its
    /// cards go, rather than say "approved" about something that never heard it.
    private func releaseCodexApprovals(for session: TerminalSession) {
        // Those in line first, so none of them is held when the one before it goes.
        for held in (codexHeldRequests.removeValue(forKey: session.id) ?? []).reversed() {
            approvalSettledInTerminal(held.approval, for: session)
        }
    }

    /// A Codex hook names its thread: follow it, which also catches a resumed conversation that
    /// the server doesn't announce as started.
    func followCodexThread(_ session: TerminalSession, json: [String: Any]) {
        guard let thread = json["session_id"] as? String else { return }
        codexServers[session.id]?.follow(thread)
    }

    /// Whether this thread's approvals reach Tako over its app-server, so its PermissionRequest
    /// hook should step aside.
    func approvesOverAppServer(_ session: TerminalSession, thread: String?) -> Bool {
        codexServers[session.id]?.follows(thread) == true
    }

    /// Takes the request through the hook's path (needs-you, banner, Sumi, Phone Mode) with a
    /// reply that answers over JSON-RPC. No decision leaves the request to the terminal.
    private func registerCodexApproval(_ approval: CodexAppServer.Approval, for session: TerminalSession, server: CodexAppServer) {
        guard let data = try? JSONSerialization.data(withJSONObject: approval.hookPayload) else { return }
        let held = registerApproval(for: session, source: CodexAppServer.source, payload: String(decoding: data, as: UTF8.self)) { [weak server] response in
            guard let decision = approval.decision(hookOutput: response.text) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { server?.respond(approval.id, result: ["decision": decision]) }
            }
        }
        if let held { codexHeldRequests[session.id, default: []].append((approval.id, held)) }
    }
}
