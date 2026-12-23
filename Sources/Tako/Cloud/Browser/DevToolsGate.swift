import Foundation

/// Stands between a cloud agent's chrome-devtools-mcp and Tako's Chromium, whose one DevTools port
/// shows every page there is. Through the gate there are only the agent's own tabs and what they
/// contain; everything else doesn't exist, and commands that reach past a page (files, downloads,
/// cookies of the browser, other targets) are refused. What isn't listed here is refused too.
///
/// It attaches to those tabs itself instead of passing on "attach to everything", so the user's
/// pages never have a debugger on them for a cloud agent. A tab added later is attached at once.
///
/// Pure: messages in, messages out. DevToolsGateServer carries them. Not thread-safe.
struct DevToolsGate {
    /// One tab: Chromium's id for the tab and for the page in it.
    struct Tab: Hashable, Sendable {
        var tab: String
        var page: String
    }

    /// What to send where after a message.
    struct Output {
        var toBrowser: [[String: Any]] = []
        var toClient: [[String: Any]] = []
        /// The message itself goes on unchanged.
        var pass = false

        static let passed = Output(pass: true)
        static let dropped = Output()
    }

    private(set) var tabs: [Tab]
    /// Targets the client may hear of: the tabs, their pages and what those contain.
    private var known: Set<String>
    /// Open sessions, each with the tab it belongs to.
    private var sessions: [String: Tab] = [:]
    /// The workers behind sessions: pages can make and end any number of them.
    private var workers: [String: String] = [:]
    private var attached = false
    /// The client's setAutoAttach, answered once the tabs are attached.
    private var waiting: (id: Any, left: Int)?
    /// The gate's own commands, numbered where a client never gets to.
    private var nextID = Self.firstOwnID
    private var own: Set<Int> = []
    private static let firstOwnID = 1_500_000_000
    /// Client commands whose answer needs a look: Target.getTargets.
    private var listings: Set<Int> = []
    /// A text to look for in the client's commands, and the tab whose page got it.
    private var mark: String?
    private(set) var marked: Tab?

    init(tabs: [Tab]) {
        self.tabs = tabs
        known = Set(tabs.flatMap { [$0.tab, $0.page] })
    }

    // MARK: - Tabs

    mutating func add(_ tab: Tab) -> Output {
        guard !tabs.contains(tab) else { return .dropped }
        tabs.append(tab)
        known.formUnion([tab.tab, tab.page])
        return attached ? Output(toBrowser: [attach(tab)]) : .dropped
    }

    /// The tab was closed. Chromium's own events tell the client.
    mutating func remove(_ tab: Tab) {
        tabs.removeAll { $0 == tab }
    }

    /// Watches for the next command that carries `text`, to learn which tab a page number means:
    /// what a page says about itself can't be trusted, where a command goes can.
    mutating func watch(for text: String) {
        mark = text
        marked = nil
    }

    private mutating func command(_ method: String, _ params: [String: Any]) -> [String: Any] {
        nextID += 1
        own.insert(nextID)
        return ["id": nextID, "method": method, "params": params]
    }

    private mutating func attach(_ tab: Tab) -> [String: Any] {
        command("Target.attachToTarget", ["targetId": tab.tab, "flatten": true])
    }

    // MARK: - Client to browser

    mutating func fromClient(_ message: [String: Any]) -> Output {
        guard let id = message["id"] as? Int, id >= 0, id < Self.firstOwnID, let method = message["method"] as? String else { return .dropped }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let session = message["sessionId"] as? String else { return toBrowserItself(id, method, params, message) }
        guard let tab = sessions[session] else { return refuse(id, session, "there is no such session") }
        if method == "Page.bringToFront" { return answer(id, session) }
        if let problem = Self.problem(method, params) { return refuse(id, session, problem) }
        if let mark, let text = Self.script(params), text.contains(mark) {
            marked = tab
            self.mark = nil
        }
        return .passed
    }

    private mutating func toBrowserItself(_ id: Int, _ method: String, _ params: [String: Any], _ message: [String: Any]) -> Output {
        switch method {
        case "Browser.getVersion": return .passed
        case "Target.setDiscoverTargets": return Output(toBrowser: [TargetFilter.narrowed(message)])
        // Tako's pages have contexts of their own that no client should name.
        case "Target.getBrowserContexts": return answer(id, nil, ["browserContextIds": [String]()])
        case "Target.setAutoAttach":
            guard !attached else { return answer(id, nil) }
            attached = true
            guard !tabs.isEmpty else { return answer(id, nil) }
            waiting = (id, tabs.count)
            return Output(toBrowser: tabs.map { attach($0) })
        case "Target.getTargets":
            listings.insert(id)
            return Output(toBrowser: [TargetFilter.narrowed(message)])
        case "Target.getTargetInfo", "Target.attachToTarget":
            guard let target = params["targetId"] as? String, known.contains(target), method == "Target.getTargetInfo" || params["flatten"] as? Bool == true
            else { return refuse(id, nil, "there is no such page") }
            return .passed
        case "Target.detachFromTarget":
            guard let session = params["sessionId"] as? String, sessions[session] != nil else { return refuse(id, nil, "there is no such session") }
            return .passed
        case "Target.activateTarget": return answer(id, nil)
        default: return refuse(id, nil, "\(method) isn't available to a cloud agent")
        }
    }

    private func answer(_ id: Any, _ session: String?, _ result: [String: Any] = [:]) -> Output {
        var reply: [String: Any] = ["id": id, "result": result]
        reply["sessionId"] = session
        return Output(toClient: [reply])
    }

    private func refuse(_ id: Any, _ session: String?, _ text: String) -> Output {
        var reply: [String: Any] = ["id": id, "error": ["code": -32000, "message": "Tako: " + text]]
        reply["sessionId"] = session
        return Output(toClient: [reply])
    }

    private static func script(_ params: [String: Any]) -> String? {
        params["functionDeclaration"] as? String ?? params["expression"] as? String
    }

    /// Domains a page's own session may use. Not here: Browser, Storage, SystemInfo, Tracing and
    /// Memory, which speak for the whole browser; IO and FileSystem, which read files; Extensions,
    /// PWA, DeviceAccess, WebAuthn, Cast and Autofill, which reach the user's things.
    private static let domains: Set<String> = [
        "Accessibility", "Animation", "Audits", "CSS", "DOM", "DOMDebugger", "DOMSnapshot", "DOMStorage", "Debugger", "Emulation", "Fetch",
        "Input", "Log", "Media", "Network", "Overlay", "Page", "Performance", "PerformanceTimeline", "Runtime", "ServiceWorker", "WebMCP",
    ]
    private static let refusedMethods: Set<String> = [
        "DOM.setFileInputFiles", "DOM.getFileInfo", "Page.setDownloadBehavior", "Page.captureSnapshot", "Page.printToPDF", "Page.setWebLifecycleState",
        "Page.startScreencast", "Page.addCompilationCache", "Page.setInterceptFileChooserDialog", "Page.close", "Page.crash",
        "Network.setCertificateTransparencyEnabled", "Network.loadNetworkResource", "Network.takeResponseBodyForInterceptionAsStream",
        "Fetch.takeResponseBodyAsStream", "Input.synthesizePinchGesture",
    ]
    private static let targetMethods: Set<String> = ["Target.setAutoAttach", "Target.detachFromTarget", "Target.getTargetInfo"]

    /// Why a command to a page may not go on, or nil.
    static func problem(_ method: String, _ params: [String: Any]) -> String? {
        let domain = method.split(separator: ".").first.map(String.init) ?? ""
        if domain == "Target" {
            // Without a target or a session named, these speak of the page they are sent to.
            guard targetMethods.contains(method), params["targetId"] == nil else { return "\(method) isn't available to a cloud agent" }
            return method != "Target.setAutoAttach" || params["flatten"] as? Bool == true ? nil : "attach with flatten"
        }
        guard domains.contains(domain), !refusedMethods.contains(method) else { return "\(method) isn't available to a cloud agent" }
        switch method {
        case "Page.navigate":
            return CloudBrowserTools.isPage(params["url"] as? String) ? nil : "only http and https pages can be opened"
        case "Input.dispatchKeyEvent":
            // Editor commands run with the Mac's own clipboard.
            if let commands = params["commands"] as? [Any], !commands.isEmpty { return "editor commands aren't available to a cloud agent" }
            // What isn't a number counts as every modifier, and as the key that copies.
            func number(_ name: String, otherwise: Int) -> Int { params[name].map { $0 as? Int ?? otherwise } ?? 0 }
            let held = number("modifiers", otherwise: 15), key = number("windowsVirtualKeyCode", otherwise: 45)
            let names = [params["key"], params["code"]].compactMap { $0 as? String }
            return (names + [""]).contains { CloudBrowserTools.usesClipboard(key: $0, number: key, modifiers: held) } ? CloudBrowserTools.clipboardIsTheUsers : nil
        case "Input.dispatchDragEvent":
            let files = (params["data"] as? [String: Any])?["files"] as? [Any] ?? []
            return files.isEmpty ? nil : "files of the Mac can't be dropped on a page"
        default: return nil
        }
    }

    // MARK: - Browser to client

    mutating func fromBrowser(_ message: [String: Any]) -> Output {
        if let id = message["id"] as? Int { return reply(id, message) }
        let params = message["params"] as? [String: Any] ?? [:]
        let info = params["targetInfo"] as? [String: Any]
        let target = info?["targetId"] as? String ?? params["targetId"] as? String
        let method = message["method"] as? String
        if let session = message["sessionId"] as? String {
            guard let tab = sessions[session] else { return .dropped }
            track(method, params, target: target, tab: tab)
            return .passed
        }
        switch method {
        case "Target.targetCreated", "Target.targetInfoChanged", "Target.targetDestroyed", "Target.targetCrashed":
            guard let target, known.contains(target) else { return .dropped }
            return .passed
        case "Target.attachedToTarget":
            guard let target, let tab = tabs.first(where: { $0.tab == target || $0.page == target }) else { return .dropped }
            track(method, params, target: target, tab: tab)
            return .passed
        case "Target.detachedFromTarget":
            guard let session = params["sessionId"] as? String, let tab = sessions[session] else { return .dropped }
            track(method, params, target: target, tab: tab)
            return .passed
        default: return .dropped
        }
    }

    private mutating func track(_ method: String?, _ params: [String: Any], target: String?, tab: Tab) {
        guard let session = params["sessionId"] as? String else { return }
        switch method {
        case "Target.attachedToTarget":
            // Found through one of the agent's own pages, so it is part of one.
            sessions[session] = tab
            if let target { known.insert(target) }
            if let target, ((params["targetInfo"] as? [String: Any])?["type"] as? String)?.hasSuffix("worker") == true { workers[session] = target }
        case "Target.detachedFromTarget":
            sessions[session] = nil
            if let worker = workers.removeValue(forKey: session) { known.remove(worker) }
        default: break
        }
    }

    private mutating func reply(_ id: Int, _ message: [String: Any]) -> Output {
        if own.remove(id) != nil {
            guard let waiting else { return .dropped }
            // A tab that closed meanwhile can't be attached; the others can.
            self.waiting = waiting.left > 1 ? (waiting.id, waiting.left - 1) : nil
            return waiting.left > 1 ? .dropped : answer(waiting.id, nil)
        }
        guard message["sessionId"] == nil, listings.remove(id) != nil, var result = message["result"] as? [String: Any] else { return .passed }
        let infos = result["targetInfos"] as? [[String: Any]] ?? []
        result["targetInfos"] = infos.filter { ($0["targetId"] as? String).map(known.contains) == true }
        return answer(id, nil, result)
    }
}
