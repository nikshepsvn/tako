import AppKit

/// A cloud agent's tabs as sessions in Tako: under the agent in the sidebar and on tiles, like a
/// local agent's browsers.
struct CloudBrowserTabs: CloudBrowserHost {
    let agent: UUID

    func tabs() async -> Result<[CloudBrowserTab], MCPToolError> { await open() }

    @MainActor private func open() async -> Result<[CloudBrowserTab], MCPToolError> {
        guard let store = CloudBrowsers.shared.store, let agent = store.sessions.first(where: { $0.id == agent }) else { return .failure(Self.gone) }
        if store.cloudBrowsers(of: agent).isEmpty { _ = store.openCloudBrowser(for: agent, url: nil) }
        var tabs: [CloudBrowserTab] = []
        for session in store.cloudBrowsers(of: agent) {
            guard let page = session.cloudPage, let surface = session.surface as? BrowserSurfaceView else { continue }
            surface.noteUse()
            guard await page.open(), let target = page.tab else {
                // The first is the one the tools need; another that won't open is left out.
                if tabs.isEmpty { return .failure(MCPToolError(message: "the browser didn't open: \(page.problem ?? "it was closed")")) }
                continue
            }
            tabs.append(CloudBrowserTab(id: session.id, target: target, title: surface.model.title, url: Self.address(surface)))
        }
        return .success(tabs)
    }

    @MainActor func open(_ url: String) async -> Result<CloudBrowserTab, MCPToolError> {
        guard let store = CloudBrowsers.shared.store, let agent = store.sessions.first(where: { $0.id == agent }) else { return .failure(Self.gone) }
        guard store.cloudBrowsers(of: agent).count < CloudBrowsers.maxTabs else {
            return .failure(MCPToolError(message: "you have \(CloudBrowsers.maxTabs) pages open, which is the most. Close one with close_page"))
        }
        let session = store.openCloudBrowser(for: agent, url: nil)
        guard let page = session.cloudPage, let surface = session.surface as? BrowserSurfaceView, await page.open(), let target = page.tab else {
            let problem = session.cloudPage?.problem ?? "it was closed"
            store.close(session)
            return .failure(MCPToolError(message: "the page didn't open: \(problem)"))
        }
        if let url = URL(string: url), url.absoluteString != "about:blank" {
            let load = await withCheckedContinuation { done in surface.open(url, limit: 10) { done.resume(returning: $0) } }
            if let error = load.error { return .failure(MCPToolError(message: "opened a page, but \(url.absoluteString.prefix(300)) didn't load: \(error)")) }
        }
        return .success(CloudBrowserTab(id: session.id, target: target, title: surface.model.title, url: Self.address(surface)))
    }

    @MainActor func close(_ tab: CloudBrowserTab) async {
        guard let store = CloudBrowsers.shared.store, let session = store.sessions.first(where: { $0.id == tab.id }), session.spec.owner == agent else { return }
        store.close(session)
    }

    @MainActor func note(tool: String, on tab: CloudBrowserTab) async {
        guard let store = CloudBrowsers.shared.store, let agent = store.sessions.first(where: { $0.id == agent }),
              let browser = store.sessions.first(where: { $0.id == tab.id }) else { return }
        browser.cloudPage?.tile?.noteUse()
        AgentBrowser.shared.noteActivity(agent: agent.label, browser: browser.label, tool: tool)
    }

    @MainActor func refused(since: Date) async -> [String] {
        guard let box = CloudBrowsers.shared.box(of: agent), let proxy = CloudBrowsers.shared.proxy(for: box) else { return [] }
        var told: Set<String> = []
        let pages = CloudBrowsers.shared.store?.sessions.filter { $0.spec.owner == agent }.compactMap(\.cloudPage) ?? []
        let downloads = pages.flatMap { $0.refusedDownloads(since: since) }.map { "the page offered a download (\($0)), which this browser refuses. Fetch it on your box instead" }
        return (proxy.refused(since: since).map(\.explanation) + downloads).filter { told.insert($0).inserted }.prefix(5).map { "Tako: " + $0 + "." }
    }

    func startHelper(_ tabs: [CloudBrowserTab]) async -> Result<any CloudBrowserTooling, MCPToolError> {
        let program: CloudBrowserHelper.Program
        switch await CloudBrowserProgram.shared.find() {
        case .success(let found): program = found
        case .failure(let error): return .failure(error)
        }
        guard let port = await CloudChromium.shared.devToolsPort(), let browser = await DevToolsSocket.browserAddress(port: port) else {
            return .failure(MCPToolError(message: "Tako's browser isn't answering. Call the tool again"))
        }
        let helper = CloudBrowserHelper(gate: DevToolsGateServer(tabs: tabs.map(\.target), browser: browser))
        guard await helper.start(program) else {
            return .failure(MCPToolError(message: "the browser tools (chrome-devtools-mcp, on the user's Mac) didn't start. Call the tool again"))
        }
        return .success(helper)
    }

    private static let gone = MCPToolError(message: "your session is closed in Tako")

    @MainActor private static func address(_ surface: BrowserSurfaceView) -> String {
        guard let url = surface.model.url, !CloudBrowserPage.isOwn(url) else { return "about:blank" }
        return url.absoluteString
    }
}

extension CloudBrowserServer {
    static let shared = CloudBrowserServer { CloudBrowserTabs(agent: $0) }
}

/// Where node and the pinned chrome-devtools-mcp are on this Mac, looked up once.
actor CloudBrowserProgram {
    static let shared = CloudBrowserProgram()
    private var found: CloudBrowserHelper.Program?

    func find() async -> Result<CloudBrowserHelper.Program, MCPToolError> {
        if let found, FileManager.default.isReadableFile(atPath: found.script), FileManager.default.isExecutableFile(atPath: found.node) { return .success(found) }
        let package = chromeDevtoolsMCP
        let result = await Task.detached(priority: .userInitiated) { () -> Result<CloudBrowserHelper.Program, MCPToolError> in
            let folders = (InstalledAgents.loginPATH() ?? "/opt/homebrew/bin:/usr/local/bin").split(separator: ":").map(String.init)
            func program(_ name: String) -> String? {
                folders.map { ($0 as NSString).appendingPathComponent(name) }.first { FileManager.default.isExecutableFile(atPath: $0) }
            }
            // A version manager's `node` may be a script that finds the real one; ask it.
            guard let node = program("node").flatMap({ Self.output(of: $0, ["-p", "process.execPath"], folders, seconds: 20) }), !node.isEmpty else {
                return .failure(MCPToolError(message: "the browser needs Node.js on the user's Mac, which Tako didn't find there"))
            }
            let version = package.split(separator: "@").last.map(String.init) ?? ""
            func script() -> String? { NpxCache.cachedBin(name: "chrome-devtools-mcp", version: version, cache: NpxCache.directory) }
            // As for local agents, npx downloads it the first time.
            if script() == nil, let npx = program("npx") { _ = Self.output(of: npx, ["-y", package, "--version"], folders, seconds: 75) }
            guard let script = script() else {
                return .failure(MCPToolError(message: "the user's Mac couldn't download \(package), which drives the browser. Try again once it is online"))
            }
            return .success(CloudBrowserHelper.Program(node: node, script: script))
        }.value
        if case .success(let program) = result { found = program }
        return result
    }

    private static func output(of program: String, _ arguments: [String], _ folders: [String], seconds: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": folders.joined(separator: ":")]) { $1 }
        guard let result = try? ChildProcess.run(process, timeout: seconds), result.succeeded else { return nil }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension TerminalSession {
    /// Set for the browsers of cloud agents.
    var cloudPage: CloudBrowserPage? { (surface as? BrowserSurfaceView)?.cloudPage }

    /// What its tile, its address bar and its row always say of a cloud agent's browser: a page can
    /// look like anything, also like one of the user's own. nil for those.
    var cloudMark: String? { cloudPage.map { CloudMark.text(owner: $0.owner, in: store) } }

    /// Its agent goes by another name now.
    func ownerRenamed() {
        (surface as? BrowserSurfaceView)?.refreshPane()
        objectWillChange.send()
    }
}

extension SessionStore {
    func cloudBrowsers(of agent: TerminalSession) -> [TerminalSession] { browsers(ownedBy: agent).filter { $0.cloudPage != nil } }

    /// A browser for a cloud agent, behind its box's fence.
    func openCloudBrowser(for agent: TerminalSession, url: URL?) -> TerminalSession {
        var spec = LaunchSpec(label: "", kind: .browser, cwd: agent.spec.cwd)
        spec.owner = agent.id
        spec.fenced = true
        spec.url = url?.absoluteString
        let browser = create(spec, select: false)
        agent.record(.note, "Opened browser @\(browser.label) on this Mac")
        return browser
    }
}
