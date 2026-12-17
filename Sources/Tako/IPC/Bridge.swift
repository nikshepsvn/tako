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
///
/// A token stands for its session exactly as the session's process tree does on the control
/// socket, with two limits: only agent sessions are served, and tools that would run something
/// on the Mac for the remote agent (`Bridge.refusedTools`) are refused.
enum Bridge {
    nonisolated(unsafe) static var port: UInt16?

    /// Tools a remote agent may not call yet: start_server would run its command on this Mac,
    /// start_agent would start an agent here, both in a folder that exists only on the box.
    static let refusedTools: Set<String> = ["start_server", "start_agent"]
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
        if let kind = HookServer.kind(in: path, under: "/permission/") {
            var permission = ControlRequest(cmd: .permission)
            permission.source = kind
            permission.payload = String(decoding: request.body, as: UTF8.self)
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

    /// Runs `body` on main with a handler acting as `session`, when it is a live agent session;
    /// otherwise answers 403 (when there's a connection to answer).
    private func onMain(_ session: String, _ connection: HTTPConnection?, _ body: @escaping @MainActor (ControlHandler) -> Void) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let agent = store.session(forEnvironmentID: session), agent.kind.isAgent else {
                    connection?.respond(status: "403 Forbidden")
                    return
                }
                body(ControlHandler(store: store, caller: .session(session)))
            }
        }
    }

    // MARK: - MCP

    private func mcp(_ body: Data, session: String, connection: HTTPConnection) {
        guard let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            let error = ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "send one JSON-RPC message as a JSON object"]] as [String: Any]
            return connection.respond(status: "400 Bad Request", contentType: "application/json", body: Self.json(error))
        }
        // Notifications and responses need no answer.
        guard message["id"] != nil, message["method"] != nil else { return connection.respond(status: "202 Accepted") }
        let store = self.store
        onMain(session, connection) { handler in
            let caller = store.session(forEnvironmentID: session)
            let send: (ControlRequest, @escaping (Result<ControlResponse, Error>) -> Void) -> Void = { request, done in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { handler.handle(request) { done(.success($0)) } }
                }
            }
            let cwd = caller?.spec.workPath ?? NSHomeDirectory()
            let core = MCPServerCore(sessionID: session, selfLabel: caller?.label, cwd: cwd, heavyCommand: nil, send: send)
            let me: (@escaping (SessionInfo?) -> Void) -> Void = { found in
                send(ControlRequest(cmd: .list)) { found((try? $0.get())?.sessions?.first { $0.id == session }) }
            }
            let answer: ([String: Any]?) -> Void = { reply in
                guard let reply else { return connection.respond(status: "202 Accepted") }
                connection.respond(status: "200 OK", contentType: "application/json", body: Self.json(reply))
            }
            if let refused = Self.refusal(message, cwd: cwd) { return answer(refused) }
            core.handle(message, isSumi: caller?.isSumi == true, me: me, respond: answer)
        }
    }

    /// The tool result for a call a remote agent may not make, or nil when it may. `cwd` is
    /// where the call's relative paths resolve on this Mac.
    static func refusal(_ message: [String: Any], cwd: String) -> [String: Any]? {
        guard message["method"] as? String == "tools/call", let id = message["id"],
              let params = message["params"] as? [String: Any], let name = params["name"] as? String else { return nil }
        let text: String
        if Bridge.refusedTools.contains(name) {
            text = "\(name) isn't available to agents on a cloud box yet: it would run on the user's Mac, not here"
        } else if name == "open_in_browser", let target = (params["arguments"] as? [String: Any])?["target"] as? String,
                  BrowserTarget.fileURL(target, cwd: cwd) != nil {
            text = "open_in_browser takes a URL here: files on this machine aren't on the user's Mac"
        } else {
            return nil
        }
        return ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]], "isError": true]]
    }

    // MARK: - Channel stream

    /// GET /mcp: a Claude session's channel as SSE. Each poll's messages are written as
    /// `notifications/claude/channel` events and acknowledged on the next poll only once
    /// written, so a message the stream never delivered is typed instead (SessionStore+Channel).
    private func openChannel(session: String, connection: HTTPConnection) {
        let store = self.store
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let agent = store.session(forEnvironmentID: session), agent.kind == .claude, SessionStore.channelsEnabled else {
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
                      let agent = store.session(forEnvironmentID: session) else { return connection.close() }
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
