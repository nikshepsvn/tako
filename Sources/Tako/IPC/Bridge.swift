import Foundation

/// The bridge: how an agent on another machine (a cloud box) reaches Tako. Tako's hook listener
/// (HookServer, 127.0.0.1 only) serves it; the box reaches that port through an SSH reverse
/// tunnel (`ssh -R <box port>:127.0.0.1:<Bridge.port>`), so on the box Tako is
/// `http://127.0.0.1:<box port>`.
///
/// API for the cloud code:
/// - `Bridge.port`: the listener's port on this Mac, fixed for this launch of Tako (nil if the
///   listener failed to start). The `-R` target. The box-side port can be any fixed number.
/// - `RemoteAgentConfig` (RemoteAgentConfig.swift): the wrapper scripts and MCP config to push.
///
/// Routes (every request carries `X-HT-Session: <HT_SESSION_ID>` and
/// `Authorization: Bearer <HT_HOOK_TOKEN>`; anything else gets 401):
/// - `POST /hook/<kind>`: the payload `ht hook <kind>` forwards (HookServer answers it).
/// - `POST /permission/<kind>`: the payload `ht permission <kind>` forwards; held open until the
///   user decides, then answered with the decision JSON (empty: the CLI's own prompt decides).
/// - `POST /statusline`: Claude's statusLine JSON.
/// - `/mcp`: Tako's MCP server (the same tools as `ht mcp`) over Streamable HTTP. POST carries
///   one JSON-RPC message and is answered with JSON; GET opens an SSE stream that carries
///   Claude channel messages (`notifications/claude/channel`). No Mcp-Session-Id: the token
///   says who is calling, so the server keeps no per-connection state.
/// - `POST /browser`: the browser tools, an MCP server of its own (Cloud/Browser/).
///
/// Only live cloud sessions are served (CloudRegistry), never Sumi, and a session reaches only
/// the cloud sessions of its own project, through the few tools BridgeScope allows.
enum Bridge {
    nonisolated(unsafe) static var port: UInt16?
}

/// Answers the bridge's routes other than hooks, as the session the token proved.
final class BridgeRouter: @unchecked Sendable {
    private let store: SessionStore
    private let lock = NSLock()
    /// The newest channel stream per session: an older one stops at its next wake.
    private var streams: [String: UUID] = [:]
    private let streamQueue = DispatchQueue(label: "dev.tako.bridge.stream", attributes: .concurrent)

    init(store: SessionStore) {
        self.store = store
    }

    func route(_ request: HookHTTPRequest, session: String, connection: HTTPConnection) {
        let path = request.route
        if path == "/mcp" {
            switch request.method {
            case "POST": return mcp(request.body, session: session, connection: connection)
            case "GET" where (request.headers["accept"] ?? "").contains("text/event-stream"):
                return openChannel(session: session, connection: connection)
            default: return connection.respond(status: "405 Method Not Allowed", headers: ["Allow": "POST"])
            }
        }
        if path == Self.browserRoute { return browser(request, session: session, connection: connection) }
        if let kind = HookServer.kind(in: path, under: "/permission/") {
            var permission = ControlRequest(cmd: .permission)
            permission.source = kind
            permission.payload = String(decoding: RemoteHooks.normalizePermission(request.body), as: UTF8.self)
            return onMain(session, connection) { handler in
                handler.handle(permission) { response in
                    let decision = response.text.flatMap { $0.isEmpty ? nil : Data($0.utf8) }
                    connection.respond(status: "200 OK", contentType: decision == nil ? nil : "application/json", body: decision)
                }
            }
        }
        if path == "/statusline" {
            var report = ControlRequest(cmd: .statusline)
            report.payload = String(decoding: request.body, as: UTF8.self)
            // Nothing to answer with: reply first, as the control socket does.
            connection.respond(status: "200 OK")
            return onMain(session, nil) { $0.handle(report) { _ in } }
        }
        connection.respond(status: "404 Not Found")
    }

    /// Runs `body` on main with a handler acting as `session`, when it is a live cloud agent;
    /// otherwise answers 403 (when there's a connection to answer).
    private func onMain(_ session: String, _ connection: HTTPConnection?, _ body: @escaping @MainActor (ControlHandler) -> Void) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let agent = store.session(forEnvironmentID: session), Self.serves(agent) else {
                    connection?.respond(status: "403 Forbidden")
                    return
                }
                body(ControlHandler(store: store, caller: .session(session)))
            }
        }
    }

    /// The id of the live cloud agent `session` names; otherwise answers 403.
    func onAgent(_ session: String, _ connection: HTTPConnection, _ body: @escaping @MainActor (UUID) -> Void) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let agent = store.session(forEnvironmentID: session), Self.serves(agent) else { return connection.respond(status: "403 Forbidden") }
                CloudBrowsers.shared.store = store
                body(agent.id)
            }
        }
    }

    @MainActor private static func serves(_ agent: TerminalSession) -> Bool {
        agent.kind.isAgent && !agent.isSumi && CloudRegistry.project(of: agent.id) != nil
    }

    // MARK: - MCP

    /// A JSON-RPC id worth echoing: a string or a number, and short.
    static func validID(_ id: Any?) -> Bool {
        if let text = id as? String { return text.utf8.count <= 256 }
        guard let number = id as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID() && number.stringValue.utf8.count <= 256
    }

    private static func rejection(_ code: Int, _ message: String) -> Data {
        json(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": code, "message": message]])
    }

    private func mcp(_ body: Data, session: String, connection: HTTPConnection) {
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return connection.respond(status: "400 Bad Request", contentType: "application/json",
                                      body: Self.rejection(-32700, "send one JSON-RPC message as a JSON object"))
        }
        // Notifications and responses need no answer.
        guard message["id"] != nil, message["method"] != nil else { return connection.respond(status: "202 Accepted") }
        guard Self.validID(message["id"]) else {
            return connection.respond(status: "400 Bad Request", contentType: "application/json",
                                      body: Self.rejection(-32600, "id must be a string or a number, at most 256 bytes"))
        }
        let store = self.store
        onMain(session, connection) { handler in
            guard let caller = store.session(forEnvironmentID: session) else { return connection.respond(status: "403 Forbidden") }
            let scope = BridgeScope(store: store, caller: caller)
            // Every request a cloud agent makes passes here, whatever tool it came from.
            let send: (ControlRequest, @escaping (Result<ControlResponse, Error>) -> Void) -> Void = { request, done in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch scope.scoped(request) {
                        case .failure(let refusal): done(.success(.failure(refusal.message)))
                        case .success(let request):
                            handler.handle(request) { response in
                                DispatchQueue.main.async {
                                    MainActor.assumeIsolated { done(.success(scope.filtered(response, for: request))) }
                                }
                            }
                        }
                    }
                }
            }
            let core = MCPServerCore(sessionID: session, selfLabel: caller.label, cwd: caller.spec.workPath, heavyCommand: nil, send: send)
            let me: (@escaping (SessionInfo?) -> Void) -> Void = { found in
                send(ControlRequest(cmd: .list)) { found((try? $0.get())?.sessions?.first { $0.id == session }) }
            }
            let answer: ([String: Any]?) -> Void = { reply in
                guard let reply = reply.map({ AskChrome.offered(Self.forBox($0)) }) else { return connection.respond(status: "202 Accepted") }
                connection.respond(status: "200 OK", contentType: "application/json", body: Self.json(reply))
            }
            if AskChrome.isCall(message) { return AskChrome.answer(message, from: caller, store: store, respond: answer) }
            if let refused = BridgeScope.refusal(message) { return answer(refused) }
            core.handle(message, isSumi: false, me: me, respond: answer)
        }
    }

    /// The server's answer with only the tools a cloud agent has, and instructions that say so.
    static func forBox(_ reply: [String: Any]) -> [String: Any] {
        guard var result = reply["result"] as? [String: Any] else { return reply }
        if let tools = result["tools"] as? [[String: Any]] {
            result["tools"] = tools.filter { ($0["name"] as? String).map(BridgeScope.tools.contains) == true }
        }
        if let instructions = result["instructions"] as? String {
            result["instructions"] = instructions + "\n\nYou run on this project's cloud box, not on the user's Mac. You can "
                + "see and message only this project's other cloud agents, with the tools listed here; the rest above doesn't apply. Helpers "
                + "you start with start_agent run in the cloud too, each in its own worktree from what is pushed to GitHub: push what "
                + "they need first. They cost the user money, so say with helpers how many the task needs, and close each with "
                + "close_terminal once you have its result."
        }
        var reply = reply
        reply["result"] = result
        return reply
    }

    // MARK: - Channel stream

    /// GET /mcp: a Claude session's channel as SSE. Each poll's messages are written as
    /// `notifications/claude/channel` events and acknowledged on the next poll only once
    /// written, so a message the stream never delivered is typed instead (SessionStore+Channel).
    private func openChannel(session: String, connection: HTTPConnection) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let agent = store.session(forEnvironmentID: session), Self.serves(agent), agent.kind == .claude, SessionStore.channelsEnabled else {
                    return connection.respond(status: "405 Method Not Allowed", headers: ["Allow": "POST"])
                }
                let generation = UUID()
                self.lock.withLock { self.streams[session] = generation }
                self.streamQueue.async {
                    guard connection.openStream(contentType: "text/event-stream") else { return connection.close() }
                    self.poll(session: session, generation: generation, acks: [], connection: connection)
                }
            }
        }
    }

    private func poll(session: String, generation: UUID, acks: [String], connection: HTTPConnection) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.lock.withLock({ self.streams[session] == generation }),
                      let agent = store.session(forEnvironmentID: session), Self.serves(agent) else { return connection.close() }
                store.subscribeChannel(agent, acks: acks) { response in
                    self.streamQueue.async {
                        guard let written = Self.write(response, to: connection) else {
                            connection.close()
                            return self.endStream(session, generation)
                        }
                        self.poll(session: session, generation: generation, acks: written, connection: connection)
                    }
                }
            }
        }
    }

    private func endStream(_ session: String, _ generation: UUID) {
        lock.withLock { if streams[session] == generation { streams[session] = nil } }
    }

    /// Writes a poll's messages as SSE events (or a keep-alive comment when there are none, which
    /// also finds a client that left). The ids written, or nil once the client is gone.
    static func write(_ response: ControlResponse, to connection: HTTPConnection) -> [String]? {
        let messages = response.messages ?? []
        guard !messages.isEmpty else { return connection.send(Data(": keep-alive\n\n".utf8)) ? [] : nil }
        let ids = response.messageIDs ?? []
        var written: [String] = []
        for (index, message) in messages.enumerated() {
            guard connection.send(sseEvent(ChannelEvent.notification(message))) else { return nil }
            if index < ids.count { written.append(ids[index]) }
        }
        return written
    }

    static func sseEvent(_ object: [String: Any]) -> Data {
        var event = Data("data: ".utf8)
        event.append(json(object))
        event.append(Data("\n\n".utf8))
        return event
    }

    static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }
}
