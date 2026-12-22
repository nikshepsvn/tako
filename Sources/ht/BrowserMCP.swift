import Foundation

/// `ht browser-mcp`: an agent's browser tools. Proxies `chrome-devtools-mcp`, which is attached
/// to Tako's Chromium and sees every Tako browser, and scopes it to this agent:
///
/// - Nothing starts until the first tool call: the handshake and tool list are answered from
///   BrowserMCPTools.swift, then Chromium, this agent's browser session and chrome-devtools-mcp
///   start on that call. If the server exits, the next call starts it again.
/// - `pageId` defaults to the agent's own browser and stops being required, so agents never act
///   on another agent's page by accident; passing another browser's pageId is still allowed.
/// - Pages of agents on cloud boxes aren't there at all: the server talks to Chromium through a gate
///   that knows only the user's own (UserPagesGate).
/// - `list_pages` names each page's Tako browser, so agents can find others by @label.
/// - `new_page` opens another Tako browser owned by this agent (a tab the user can see under it)
///   and makes it the default; `close_page` closes only tabs the agent opened, never its first
///   browser or another agent's.
func runBrowserMCP(port: Int) -> Never {
    let proxy = BrowserProxy(port: port)
    proxy.run()
}

private final class BrowserProxy: @unchecked Sendable {
    /// Where chrome-devtools-mcp attaches; follows the browser if it had to take another port.
    private var browserURL: String
    private var staticTools: [String: Any] = [:]
    private let outputLock = NSLock()
    private let stateLock = NSLock()
    /// Held while the browser and server are started, so concurrent first calls start one.
    private let startLock = NSLock()

    /// Writes to the server come from the read loop (cancellations) and from the call queue.
    private let inputLock = NSLock()
    /// Tool calls run here, one after another, so the read loop stays free for pings and
    /// cancellations while one waits for Chromium or the server.
    private let calls = DispatchQueue(label: "dev.tako.browser-mcp.calls")
    private let running = DispatchGroup()

    // Guarded by stateLock.
    /// The agent's handshake, replayed to each server that is started.
    private var handshake: [String] = []
    /// Calls waiting their turn, and those among them the agent has cancelled.
    private var queued: Set<String> = []
    private var cancelled: Set<String> = []
    private var child: Process?
    private var toChild: FileHandle?
    /// What the running server sees of Chromium.
    private var gate: UserPagesGateServer?
    /// Agent requests the running server hasn't answered, by id key; failed if it exits.
    private var pending: [String: Any] = [:]
    private var hiddenReplies: [String: [String: Any]] = [:]
    private var hiddenWaiters: [String: DispatchSemaphore] = [:]
    private var rewrites: [String: Rewrite] = [:]
    private var pages = BrowserPages()
    private var ownLabel: String?
    /// A different endpoint Tako reported while the server was running; the next call restarts there.
    private var movedEndpoint: String?
    /// Tabs this agent opened with new_page, and the one tools act on by default (nil: ownLabel).
    private var openedLabels: Set<String> = []
    /// Closed tabs whose Chromium page lingers after Tako closes its browser; hidden from list_pages.
    private var closedLabels: Set<String> = []
    private var activeLabel: String?
    private var pageScopedTools: Set<String> = []

    private var hiddenCounter = 0
    /// chrome-devtools-mcp idle this long is stopped; the next tool call starts it again.
    private var lastActivity = Date()
    private static let idleLimit: TimeInterval = 600
    private var mapRefreshedAt = Date.distantPast

    private enum Rewrite { case initialize, toolsList, listPages, input(String) }

    init(port: Int) {
        browserURL = "http://127.0.0.1:\(port)"
    }

    func run() -> Never {
        // A server that died mid-write must not take the proxy with it.
        signal(SIGPIPE, SIG_IGN)
        let capture = (try? JSONSerialization.jsonObject(with: Data(browserMCPCapture.utf8))) as? [String: Any] ?? [:]
        staticTools = rewritten(["result": ["tools": capture["tools"] ?? []]], .toolsList)["result"] as? [String: Any] ?? [:]
        // The server goes when the agent does.
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [self] in
                if let process = withState({ self.child }) { ProcessGroup.terminate(leader: process.processIdentifier, grace: 1) }
                exit(0)
            }
            source.resume()
            sources.append(source)
        }
        let idle = DispatchSource.makeTimerSource(queue: .global())
        idle.schedule(deadline: .now() + 60, repeating: 60)
        idle.setEventHandler { [self] in
            let process = withState { () -> Process? in
                guard let child = self.child, self.pending.isEmpty, self.hiddenWaiters.isEmpty,
                      Date().timeIntervalSince(self.lastActivity) > Self.idleLimit else { return nil }
                return child
            }
            if let process { stopServer(process) }
        }
        idle.resume()
        // An agent killed outright never closes our stdin when a grandchild still holds it.
        let watch = ParentWatch.start { [self] in shutDown(grace: 1) }
        while let line = readLine(strippingNewline: false) {
            handleAgentLine(line, capture: capture)
        }
        // Whoever pipes calls in and closes its end still gets them sent.
        _ = running.wait(timeout: .now() + 20)
        idle.cancel()
        watch.cancel()
        shutDown(grace: 3)
    }

    /// Closes the server's stdin and gives it `grace` to exit, then stops its whole process
    /// group, so nothing it started (npx's node server) is left behind.
    private func shutDown(grace: TimeInterval) -> Never {
        let (process, input) = withState { (self.child, self.toChild) }
        try? input?.close()
        if let process {
            let deadline = Date().addingTimeInterval(grace)
            while process.isRunning, Date() < deadline { usleep(50_000) }
            ProcessGroup.terminate(leader: process.processIdentifier, grace: 1)
        }
        exit(process.map { $0.isRunning ? 0 : $0.terminationStatus } ?? 0)
    }

    // MARK: - Server process

    private var serverRunning: Bool { withState { self.child != nil } }

    /// The gate to the browser at `browserURL`, and the address chrome-devtools-mcp gets for it.
    private func openGate() -> (gate: UserPagesGateServer, address: String)? {
        guard let port = URLComponents(string: browserURL)?.port else { return nil }
        let gate = UserPagesGateServer(browserPort: port)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var address: String?
        Task.detached {
            address = await gate.start()
            done.signal()
        }
        done.wait()
        return address.map { (gate, $0) }
    }

    /// Starts chrome-devtools-mcp at a gate to `browserURL` and replays the agent's handshake to it.
    private func startServer() -> Bool {
        guard let (gate, address) = openGate() else {
            FileHandle.standardError.write(Data("ht: couldn't open the way to Tako's browser at \(browserURL)\n".utf8))
            return false
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        // npx stays running as the server's parent (~80MB), so run a cached copy with node directly.
        let command = cachedServerScript().map { ["node", $0] } ?? ["npx", "-y", chromeDevtoolsMCP]
        process.arguments = command + ["--ws-endpoint", address,
                                       "--no-usage-statistics", "--no-performance-crux"]
        var environment = ProcessInfo.processInfo.environment
        environment["CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS"] = "1"
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        do { try process.run() } catch {
            FileHandle.standardError.write(Data("ht: couldn't start chrome-devtools-mcp (\(command[0])): \(error)\n".utf8))
            gate.close()
            return false
        }
        withState {
            self.child = process
            self.toChild = input.fileHandleForWriting
            self.gate = gate
        }
        Thread.detachNewThread { [self] in relayChildOutput(from: output, of: process) }
        // Their replies are ours to swallow: the agent already got them. The first start may
        // include npx downloading the package.
        for line in withState({ self.handshake }) {
            guard var message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            guard message["id"] != nil else {
                sendToChild(line)
                continue
            }
            message["id"] = "ht-handshake"
            let semaphore = DispatchSemaphore(value: 0)
            withState { self.hiddenWaiters["ht-handshake"] = semaphore }
            let answered = sendToChild(message) && semaphore.wait(timeout: .now() + 120) == .success
            let reply = withState { () -> [String: Any]? in
                self.hiddenWaiters["ht-handshake"] = nil
                return self.hiddenReplies.removeValue(forKey: "ht-handshake")
            }
            guard answered, reply != nil else {
                stopServer(process)
                return false
            }
        }
        return withState { self.child === process }
    }

    /// The pinned server's entry script in npx's cache, if an earlier npx run downloaded it.
    private func cachedServerScript() -> String? {
        guard let version = chromeDevtoolsMCP.split(separator: "@").last.map(String.init) else { return nil }
        return NpxCache.cachedBin(name: "chrome-devtools-mcp", version: version, cache: NpxCache.directory)
    }

    private func stopServer(_ process: Process) {
        let input = withState { () -> FileHandle? in
            guard self.child === process else { return nil }
            self.child = nil
            defer { self.toChild = nil }
            return self.toChild
        }
        try? input?.close()
        ProcessGroup.terminateSoon(leader: process.processIdentifier, grace: 3)
        childGone(process)
    }

    /// Starts the server again so it sees pages opened since it attached. The agent's calls in
    /// flight get up to 10 seconds to be answered first, since stopping the server fails them.
    private func restartServer() -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while withState({ !self.pending.isEmpty }), Date() < deadline { usleep(50_000) }
        startLock.lock()
        defer { startLock.unlock() }
        if let process = withState({ self.child }) { stopServer(process) }
        return startServer()
    }

    /// The server exited: fail what it was asked and let the next call start a new one.
    private func childGone(_ process: Process) {
        withState { () -> UserPagesGateServer? in
            // A server started since has its own.
            guard self.child == nil || self.child === process else { return nil }
            defer { self.gate = nil }
            return self.gate
        }?.close()
        let (orphans, waiters) = withState { () -> ([Any], [DispatchSemaphore]) in
            if self.child === process {
                self.child = nil
                self.toChild = nil
            }
            guard self.child == nil else { return ([], []) }
            let orphans = Array(self.pending.values), waiters = Array(self.hiddenWaiters.values)
            for key in self.pending.keys { self.rewrites[key] = nil }
            // A new server numbers its pages afresh.
            self.pages.current = [:]
            self.pending = [:]
            self.hiddenWaiters = [:]
            return (orphans, waiters)
        }
        waiters.forEach { $0.signal() }
        for id in orphans {
            replyRPCError(id: id, "chrome-devtools-mcp exited before answering. Call the tool again to restart it.")
        }
    }

    // MARK: - Agent → server

    private func handleAgentLine(_ line: String, capture: [String: Any]) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let method = message["method"] as? String else {
            sendToChild(line)
            return
        }
        if ["initialize", "notifications/initialized", "logging/setLevel"].contains(method) {
            withState { self.handshake.append(line) }
        }
        guard let id = message["id"] else {
            if method == "notifications/cancelled", let request = (message["params"] as? [String: Any])?["requestId"] { cancel(request) }
            sendToChild(line)
            return
        }
        switch method {
        case "initialize":
            var result = capture["initialize"] as? [String: Any] ?? [:]
            let requested = (message["params"] as? [String: Any])?["protocolVersion"] as? String
            result["protocolVersion"] = requested.flatMap { supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? supportedProtocolVersions[0]
            writeToAgent(rewritten(["jsonrpc": "2.0", "id": id, "result": result], .initialize))
        case "tools/list":
            writeToAgent(["jsonrpc": "2.0", "id": id, "result": staticTools])
        case "ping":
            writeToAgent(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
        case "tools/call":
            enqueue(message, id: id)
        default:
            if serverRunning {
                forward(message, id: id)
            } else if method == "logging/setLevel" {
                writeToAgent(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
            } else {
                replyRPCError(id: id, code: -32601, "Method not found: \(method)")
            }
        }
    }

    private func enqueue(_ message: [String: Any], id: Any) {
        let key = mcpRequestKey(id)
        withState { _ = self.queued.insert(key) }
        calls.async(group: running) { [self] in
            let dropped = withState { () -> Bool in
                self.queued.remove(key)
                return self.cancelled.remove(key) != nil
            }
            if !dropped { handleToolCall(message, id: id) }
        }
    }

    /// A call still waiting its turn is dropped. One already with the server is no longer waited
    /// for; the server is told too, and never answers it.
    private func cancel(_ id: Any) {
        let key = mcpRequestKey(id)
        withState {
            if self.queued.contains(key) { self.cancelled.insert(key) }
            self.pending[key] = nil
            self.rewrites[key] = nil
        }
    }

    private func handleToolCall(_ message: [String: Any], id: Any) {
        var message = message
        var params = message["params"] as? [String: Any] ?? [:]
        switch BrowserToolList.unfolded(params) {
        case .success(let known): params = known
        case .failure(let error): return replyError(id: id, error.message)
        }
        message["params"] = params
        let tool = params["name"] as? String ?? ""
        startLock.lock()
        let own: String, fresh: Bool
        switch ensureBrowser(tool: tool) {
        case .success(let browser):
            own = browser.label
            fresh = browser.fresh
        case .failure(let error):
            startLock.unlock()
            return replyError(id: id, "Tako's browser isn't available: \(error.message)")
        }
        guard serverRunning || startServer() else {
            startLock.unlock()
            replyRPCError(id: id, "Couldn't start the browser tools (chrome-devtools-mcp via npx). Check that Node.js and npx are installed.")
            return
        }
        if fresh { refreshPageMap(alreadyMarked: true) }
        startLock.unlock()
        if tool == "new_page" {
            openTab(params["arguments"] as? [String: Any] ?? [:], id: id)
            return
        }
        if tool == "close_page" {
            closeTab(params["arguments"] as? [String: Any] ?? [:], id: id, own: own)
            return
        }
        if tool == "list_pages" {
            refreshPageMap()
            track(id, .listPages)
        } else if pageScoped(tool) {
            var arguments = params["arguments"] as? [String: Any] ?? [:]
            let active = withState { self.activeLabel } ?? own
            let labelBefore = withState { self.ownLabel }
            var untagged = 0
            if staleMap() || ownPage(active) == nil { untagged = refreshPageMap() }
            // The refresh's mark names the agent's browser anew (another one if the user closed it).
            let mine = withState { self.ownLabel } ?? own
            var requested: Int?
            if let given = arguments["pageId"], !(given is NSNull) {
                switch withState({ self.pages.resolve(given) }) {
                case .success(let page): requested = page
                case .failure(let error): return replyError(id: id, error.message)
                }
            }
            // Selecting another agent's browser is allowed (like naming it in any call), but only
            // the agent's own tabs become its default page.
            if tool == "select_page", let requested, let chosen = label(ofPage: requested),
               chosen == mine || withState({ self.openedLabels.contains(chosen) }) {
                withState { self.activeLabel = chosen }
            }
            // Naming another Tako browser is allowed; without a pageId it's the agent's own (the
            // tab it last opened or selected, else its first browser).
            if let requested {
                arguments["pageId"] = requested
            } else {
                var found = ownPage(active) ?? ownPage(mine)
                // A page mid-load has no tag yet: give it a moment rather than restarting the server.
                if found == nil, untagged > 0 {
                    Thread.sleep(forTimeInterval: 0.3)
                    untagged = refreshPageMap(alreadyMarked: true)
                    found = ownPage(active) ?? ownPage(mine)
                }
                // A browser Tako made since the server attached is invisible to it until it restarts.
                let newBrowser = withState { self.ownLabel } != labelBefore
                if found == nil, untagged == 0 || newBrowser, restartServer() {
                    refreshPageMap(alreadyMarked: true)
                    found = ownPage(active) ?? ownPage(mine)
                }
                // Without a pageId the server would act on whichever page is selected, maybe another agent's.
                guard let page = found else {
                    replyError(id: id, "Couldn't find your Tako browser. Call the tool again; if it keeps failing, ask the user to check the browser in Tako.")
                    return
                }
                arguments["pageId"] = page
            }
            params["arguments"] = arguments
            message["params"] = params
            track(id, .input(tool))
        }
        forward(message, id: id)
    }

    /// new_page: Tako opens another browser owned by this agent; it becomes the default page.
    private func openTab(_ arguments: [String: Any], id: Any) {
        var req = ControlRequest(cmd: .browser)
        req.from = callerSession
        req.text = "new_tab"
        req.command = arguments["url"] as? String
        let response: ControlResponse
        switch askTako(req, timeout: 30) {
        case .success(let reply): response = reply
        case .failure(let error): return replyError(id: id, "Couldn't open a tab: \(error.message)")
        }
        guard let label = response.text else { return replyError(id: id, "Tako didn't say which tab it opened; see list_pages.") }
        withState {
            self.openedLabels.insert(label)
            self.closedLabels.remove(label)
            self.activeLabel = label
        }
        // chrome-devtools-mcp only sees the pages that existed when it attached, so it starts
        // again to pick up the new one (the page map is relearned from the new server).
        guard restartServer() else {
            replyRPCError(id: id, "Opened @\(label), but couldn't restart the browser tools. Call a tool again to retry.")
            return
        }
        refreshPageMap(alreadyMarked: true)
        // The server numbered every page again, so the agent is told all the numbers again.
        let listing = withState { () -> String in
            self.pages.tell()
            return self.pages.listing
        }
        replyText(id: id, (["Opened a new tab @\(label). It is now your default page. Page numbers now: \(listing)."]
            + [response.note].compactMap { $0 }).joined(separator: "\n"))
    }

    /// close_page: only tabs this agent opened. Its first browser and other agents' stay.
    private func closeTab(_ arguments: [String: Any], id: Any, own: String) {
        refreshPageMap()
        guard let given = arguments["pageId"], !(given is NSNull) else {
            return replyError(id: id, "Pass the pageId of a tab you opened (see list_pages).")
        }
        let page: Int
        switch withState({ self.pages.resolve(given) }) {
        case .success(let found): page = found
        case .failure(let error): return replyError(id: id, error.message)
        }
        guard let label = label(ofPage: page) else { return replyError(id: id, "That page just closed.") }
        guard label != own, withState({ self.openedLabels.contains(label) }) else {
            replyError(id: id, label == own
                ? "That's your main browser; it stays open. Close only tabs you opened with new_page."
                : "Page \(page) (@\(label)) isn't a tab you opened, so it can't be closed from here.")
            return
        }
        var req = ControlRequest(cmd: .browser)
        req.from = callerSession
        req.text = "close_tab"
        req.target = label
        if case .failure(let error) = askTako(req, timeout: 10) {
            return replyError(id: id, "Tako couldn't close @\(label): \(error.message)")
        }
        withState {
            self.openedLabels.remove(label)
            self.closedLabels.insert(label)
            if self.activeLabel == label { self.activeLabel = nil }
        }
        refreshPageMap()
        replyText(id: id, "Closed @\(label).")
    }

    /// Sends an agent request to the server, failing it if there is no server to answer.
    private func forward(_ message: [String: Any], id: Any) {
        let key = mcpRequestKey(id)
        let registered = withState { () -> Bool in
            guard self.child != nil else { return false }
            self.lastActivity = Date()
            self.pending[key] = id
            return true
        }
        guard registered, sendToChild(message) else {
            let orphaned = withState { () -> Bool in
                self.rewrites[key] = nil
                return self.pending.removeValue(forKey: key) != nil || !registered
            }
            if orphaned { replyRPCError(id: id, "chrome-devtools-mcp isn't running. Call the tool again to restart it.") }
            return
        }
    }

    // MARK: - Tako

    /// Tako's reply, or its own words for why not.
    private func askTako(_ request: ControlRequest, timeout: Int) -> Result<ControlResponse, MCPToolError> {
        do {
            let response = try sendControlRequest(request, timeout: timeout)
            return response.ok ? .success(response) : .failure(MCPToolError(message: response.error ?? "Tako refused"))
        } catch {
            return .failure(MCPToolError(message: (error as? SocketClientError)?.advice ?? "\(error)"))
        }
    }

    /// Starts Chromium and this agent's browser when there is no server yet (blocking only that
    /// call), learning its endpoint; afterwards just reports the action for the
    /// "@agent · click" indicator. `fresh` means the page map has to be learned again.
    private func ensureBrowser(tool: String) -> Result<(label: String, fresh: Bool), MCPToolError> {
        var req = ControlRequest(cmd: .browser)
        req.from = callerSession
        req.text = tool
        // Tako keeps the tab being driven awake.
        req.target = withState { self.activeLabel }
        if let moved = withState({ () -> String? in
            defer { self.movedEndpoint = nil }
            return self.movedEndpoint
        }), moved != browserURL, let process = withState({ self.child }) {
            // The browser took another port while the server ran: restart it there (the handshake is replayed).
            browserURL = moved
            stopServer(process)
        }
        if let ownLabel = withState({ self.ownLabel }), serverRunning {
            DispatchQueue.global().async { [self] in
                if let endpoint = (try? sendControlRequest(req, timeout: 2))?.endpoint, endpoint != browserURL {
                    withState { self.movedEndpoint = endpoint }
                }
            }
            return .success((ownLabel, false))
        }
        return askTako(req, timeout: 30).flatMap { response in
            guard let label = response.text else { return .failure(MCPToolError(message: "Tako didn't name your browser")) }
            if let endpoint = response.endpoint { browserURL = endpoint }
            withState { self.ownLabel = label }
            return .success((label, true))
        }
    }

    /// Learns which chrome-devtools-mcp page number is which Tako browser: Tako tags
    /// each page with its label, and each page is asked for its tag.
    /// Returns how many listed pages had no readable tag (usually still loading).
    @discardableResult
    private func refreshPageMap(alreadyMarked: Bool = false) -> Int {
        if !alreadyMarked {
            var req = ControlRequest(cmd: .browser)
            req.from = callerSession
            req.text = "mark"
            // It replies with the agent's browser, which Tako makes again if the user closed it.
            if let response = try? sendControlRequest(req, timeout: 5), response.ok, let label = response.text {
                withState { self.ownLabel = label }
            }
        }
        guard let listing = hiddenCall("list_pages", [:]) else { return 0 }
        let previous = withState { self.pages.current }
        var map: [Int: String] = [:]
        var untagged = 0
        for page in pageNumbers(in: listing) {
            // Only reads the tag, so there's no DOM to wait for.
            let reply = hiddenCall("evaluate_script", ["pageId": page, "function": "() => window.__tako ?? null",
                                                       "waitForStableDom": false], timeout: 5)
            if let reply, let tag = pageTag(in: reply) {
                map[page] = tag
                continue
            }
            // Navigation wipes the tag until the load ends; keep what the page was known as.
            untagged += 1
            if let known = previous[page] { map[page] = known }
        }
        withState {
            self.pages.current = map
            self.mapRefreshedAt = Date()
        }
        return untagged
    }

    private func staleMap() -> Bool { withState { Date().timeIntervalSince(self.mapRefreshedAt) > 15 } }
    private func ownPage(_ label: String) -> Int? { withState { self.pages.number(of: label) } }
    private func label(ofPage page: Int) -> String? { withState { self.pages.current[page] } }
    private func pageScoped(_ tool: String) -> Bool { withState { self.pageScopedTools.contains(tool) } }

    // MARK: - Hidden calls

    /// A tool call of our own; its reply is consumed here, never shown to the agent.
    private func hiddenCall(_ tool: String, _ arguments: [String: Any], timeout: Double = 15) -> String? {
        let id = withState { () -> String in
            self.hiddenCounter += 1
            return "ht-\(self.hiddenCounter)"
        }
        let semaphore = DispatchSemaphore(value: 0)
        withState { self.hiddenWaiters[id] = semaphore }
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
        guard sendToChild(message), semaphore.wait(timeout: .now() + timeout) == .success else {
            withState { self.hiddenWaiters[id] = nil }
            return nil
        }
        let reply = withState { self.hiddenReplies.removeValue(forKey: id) }
        return text(of: reply)
    }

    // MARK: - Server → agent

    private func relayChildOutput(from pipe: Pipe, of process: Process) {
        defer { childGone(process) }
        // A dup, so closing the stream doesn't close the Pipe's own descriptor twice.
        guard let stream = fdopen(dup(pipe.fileHandleForReading.fileDescriptor), "r") else { return }
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(buffer); fclose(stream) }
        while getline(&buffer, &capacity, stream) > 0, let buffer {
            let line = String(cString: buffer)
            withState { self.lastActivity = Date() }
            handleServerLine(line)
        }
    }

    private func handleServerLine(_ line: String) {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = message["id"] else {
            writeToAgent(line)
            return
        }
        let key = mcpRequestKey(id)
        if message["method"] == nil { withState { self.pending[key] = nil } }
        // Hidden calls use string ids and are keyed by them directly.
        if let hiddenKey = id as? String, let waiter = withState({ self.hiddenWaiters.removeValue(forKey: hiddenKey) }) {
            withState { self.hiddenReplies[hiddenKey] = message }
            waiter.signal()
            return
        }
        guard let rewrite = withState({ self.rewrites.removeValue(forKey: key) }) else {
            // A late reply to one of our own timed-out hidden requests is not the agent's to see.
            if message["method"] == nil, let text = id as? String, text.hasPrefix("ht-") { return }
            writeToAgent(line)
            return
        }
        writeToAgent(rewritten(message, rewrite))
    }

    private func rewritten(_ message: [String: Any], _ rewrite: Rewrite) -> [String: Any] {
        var message = message
        guard var result = message["result"] as? [String: Any] else { return message }
        switch rewrite {
        case .initialize:
            let note = BrowserToolList.instructions
            let existing = result["instructions"] as? String
            result["instructions"] = existing.map { note + "\n\n" + $0 } ?? note
        case .toolsList:
            let offered = BrowserToolList.offered(result["tools"] as? [[String: Any]] ?? [])
            withState { self.pageScopedTools = offered.pageScoped }
            result["tools"] = offered.tools
        case .listPages:
            let own = withState { self.ownLabel }
            let (opened, closed) = withState { (self.openedLabels, self.closedLabels) }
            let labels = withState { () -> [Int: String] in
                self.pages.tell()
                return self.pages.current
            }
            if var content = result["content"] as? [[String: Any]] {
                for index in content.indices {
                    guard let text = content[index]["text"] as? String else { continue }
                    content[index]["text"] = text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> String? in
                        guard let page = pageNumber(in: line), let label = labels[page] else { return String(line) }
                        if closed.contains(label) { return nil }
                        return line + "  — @\(label)" + (label == own ? " (your browser)" : opened.contains(label) ? " (your tab)" : "")
                    }.joined(separator: "\n")
                }
                result["content"] = content
            }
        case .input(let tool):
            guard result["isError"] as? Bool == true, var content = result["content"] as? [[String: Any]],
                  let advice = BrowserToolList.inputAdvice(tool: tool, error: content.compactMap { $0["text"] as? String }.joined(separator: "\n"))
            else { return message }
            content.append(["type": "text", "text": advice])
            result["content"] = content
        }
        message["result"] = result
        return message
    }

    // MARK: - Plumbing

    private func track(_ id: Any, _ rewrite: Rewrite) { withState { self.rewrites[mcpRequestKey(id)] = rewrite } }

    private func replyText(id: Any, _ text: String) {
        writeToAgent(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]]]])
    }

    private func replyError(id: Any, _ text: String) {
        writeToAgent(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]], "isError": true]])
    }

    private func replyRPCError(id: Any, code: Int = -32603, _ text: String) {
        writeToAgent(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": text]])
    }

    /// False when no server is running or it has gone away.
    @discardableResult
    private func sendToChild(_ line: String) -> Bool {
        guard let handle = withState({ self.toChild }) else { return false }
        inputLock.lock()
        defer { inputLock.unlock() }
        return (try? handle.write(contentsOf: Data(line.utf8))) != nil
    }

    @discardableResult
    private func sendToChild(_ message: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        return sendToChild(String(decoding: data, as: UTF8.self) + "\n")
    }

    private func writeToAgent(_ line: String) {
        outputLock.lock()
        FileHandle.standardOutput.write(Data(line.utf8))
        outputLock.unlock()
    }

    private func writeToAgent(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        writeToAgent(String(decoding: data, as: UTF8.self) + "\n")
    }

    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}

/// What the MCP SDK in chrome-devtools-mcp@1.10.1 negotiates, newest first.
private let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07"]

// MARK: - Parsing chrome-devtools-mcp's text output

/// Nil for an error reply: its message is not the tool's output.
private func text(of message: [String: Any]?) -> String? {
    let result = message?["result"] as? [String: Any]
    if result?["isError"] as? Bool == true { return nil }
    let content = result?["content"] as? [[String: Any]]
    return content?.compactMap { $0["text"] as? String }.joined(separator: "\n")
}

/// Lines like "2: Example Domain (https://example.com/) [selected]".
private func pageNumber(in line: Substring) -> Int? {
    let trimmed = line.drop { $0 == " " }
    guard let colon = trimmed.firstIndex(of: ":") else { return nil }
    return Int(trimmed[..<colon])
}

private func pageNumbers(in listing: String) -> [Int] {
    listing.split(separator: "\n").compactMap(pageNumber(in:))
}

/// evaluate_script replies with the value as JSON in a ```json code block: `"charlie"` or `null`.
/// Without that block, falls back to the first quoted string.
private func pageTag(in text: String) -> String? {
    guard let fence = text.range(of: "```json") else { return firstQuotedString(in: text) }
    let body = text[fence.upperBound...]
    let json = body.range(of: "```").map { body[..<$0.lowerBound] } ?? body
    let value = (try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)) as? String
    return value?.isEmpty == false ? value : nil
}

private func firstQuotedString(in text: String) -> String? {
    guard let start = text.firstIndex(of: "\"") else { return nil }
    let rest = text[text.index(after: start)...]
    guard let end = rest.firstIndex(of: "\"") else { return nil }
    let value = String(rest[..<end])
    return value.isEmpty ? nil : value
}
