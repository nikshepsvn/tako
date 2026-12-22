import Foundation

/// Tako's MCP server over stdio (newline-delimited JSON-RPC 2.0), for agents on this Mac. The
/// tools and answers are `MCPServerCore`'s, shared with Tako's HTTP bridge; each tool call is
/// forwarded to the Tako app over the control socket, tagged with this terminal's session id so
/// the app knows who is asking and can apply its rules.
func runMCPServer() -> Never {
    let sessionID = ProcessInfo.processInfo.environment["HT_SESSION_ID"]
    let core = MCPServerCore(
        sessionID: sessionID,
        selfLabel: ProcessInfo.processInfo.environment["HT_LABEL"],
        cwd: FileManager.default.currentDirectoryPath,
        heavyCommand: heavyCommand,
        send: { request, completion in completion(askTako(request, cancel: nil)) })
    let me: (@escaping (SessionInfo?) -> Void) -> Void = { $0(lookUpSelf(sessionID).info) }
    let emit: ([String: Any]?) -> Void = { reply in if let reply { write(reply) } }
    let calls = MCPCallRunner(emit: { write($0) })
    var isSumi = false
    // Tako couldn't say who this is yet, so the next request that needs it asks again.
    var unsure = false
    // Stdin's EOF normally ends this; an agent killed outright may never send it.
    let parentWatch = ParentWatch.start { exit(0) }

    while let line = readLine(strippingNewline: true) {
        guard !line.isEmpty,
              let data = line.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        let method = message["method"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"] else {
            // The only notification that asks for anything; the others need no reply.
            if method == "notifications/cancelled", let request = params["requestId"] { calls.cancel(id: request) }
            continue
        }

        if method == "initialize" {
            if ProcessInfo.processInfo.environment["HT_CHANNELS"] == "1" { startChannelLoop() }
            let (info, answered) = lookUpSelf(sessionID)
            isSumi = info?.sumi == true
            unsure = !answered
            core.handle(message, isSumi: isSumi, me: { $0(info) }, respond: emit)
            continue
        }
        if unsure, method == "tools/list" || method == "tools/call" {
            let (info, answered) = lookUpSelf(sessionID)
            isSumi = info?.sumi == true
            unsure = !answered
        }
        // Every call leaves this loop: one that waits must not hold up the others, or a ping.
        if method == "tools/call" {
            let sumi = isSumi
            calls.start(id: id, lane: mcpToolLane(params["name"] as? String ?? "")) { cancel in
                var asking = core
                asking.send = { request, completion in completion(askTako(request, cancel: cancel)) }
                // `send` answers before it returns, so the reply is here when `handle` is done.
                var answer: [String: Any]?
                asking.handle(message, isSumi: sumi, me: me) { answer = $0 }
                return answer
            }
            continue
        }
        core.handle(message, isSumi: isSumi, me: me, respond: emit)
    }
    calls.drain(seconds: 5)
    parentWatch.cancel()
    exit(0)
}

/// This terminal as Tako lists it, and whether Tako answered. Waits two seconds at most: the CLI
/// holds its own start for this handshake, so a busy Tako would otherwise stop every agent's.
private func lookUpSelf(_ sessionID: String?) -> (info: SessionInfo?, answered: Bool) {
    guard let sessionID else { return (nil, true) }
    guard let response = try? sendControlRequest(ControlRequest(cmd: .list), timeout: 2) else { return (nil, false) }
    return (response.sessions?.first { $0.id == sessionID }, true)
}

private func askTako(_ request: ControlRequest, cancel: ControlRequestCancel?) -> Result<ControlResponse, Error> {
    Result { try sendControlRequest(request, timeout: agentToolSocketTimeout(request), cancel: cancel) }
}

/// `ht heavy --` by the path this server runs from: agents' shells may not have `ht` on PATH.
private var heavyCommand: String {
    let path = CommandLine.arguments.first ?? ""
    return (path.hasPrefix("/") ? path : "ht") + " heavy --"
}

private let stdoutLock = NSLock()

private func write(_ object: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
    data.append(0x0A)
    stdoutLock.lock()
    FileHandle.standardOutput.write(data)
    stdoutLock.unlock()
}

/// Channel mode: long-poll Tako for messages addressed to this session, push each one into
/// Claude as a `notifications/claude/channel` event, and acknowledge it on the next poll.
private let channelLoopStarted = NSLock()
private nonisolated(unsafe) var channelLoopRunning = false

private func startChannelLoop() {
    channelLoopStarted.lock()
    defer { channelLoopStarted.unlock() }
    guard !channelLoopRunning else { return }
    channelLoopRunning = true
    Thread.detachNewThread {
        var poller = ChannelPoller()
        while true {
            guard let response = try? sendControlRequest(poller.nextRequest(), timeout: 60) else {
                Thread.sleep(forTimeInterval: 2)
                continue
            }
            poller.received(response) { write($0) }
        }
    }
}

/// A server with no tools, for an agent outside Tako that still has Tako's servers configured:
/// agy keeps MCP servers in one global file, so its sessions outside Tako start them too
/// (`--only-in-tako`). Answers the handshake and lists nothing, so no tool shows up there.
func runIdleMCPServer(name: String) -> Never {
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = message["id"] else { continue }
        let params = message["params"] as? [String: Any] ?? [:]
        switch message["method"] as? String ?? "" {
        case "initialize":
            write(["jsonrpc": "2.0", "id": id, "result": [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": name, "version": "0.1.0"],
                "instructions": "Tako's tools work only in agents started from Tako.",
            ] as [String: Any]])
        case "tools/list":
            write(["jsonrpc": "2.0", "id": id, "result": ["tools": []]])
        case "ping":
            write(["jsonrpc": "2.0", "id": id, "result": [:]])
        default:
            write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "not running inside Tako"]])
        }
    }
    exit(0)
}
