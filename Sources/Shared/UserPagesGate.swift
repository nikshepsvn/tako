import Foundation

/// What a DevTools gate sends where after a message.
struct DevToolsOutput {
    var toBrowser: [[String: Any]] = []
    var toClient: [[String: Any]] = []
    /// The message itself goes on unchanged.
    var pass = false

    static let passed = DevToolsOutput(pass: true)
    static let dropped = DevToolsOutput()
}

/// Stands between a local agent's chrome-devtools-mcp and Tako's Chromium, so that the pages of
/// agents on cloud boxes don't exist for it: they can't pass for an agent's browser, and one that
/// never answers holds nobody up. A page is the user's when Chromium says it is in the user's own
/// profile (its browser context), which no page has a say in. What isn't known to be is left out.
///
/// It attaches to the user's pages itself instead of passing on "attach to everything", which
/// would put a debugger on the others too.
///
/// This protects local agents from cloud pages, not the other way round: an agent with a shell
/// reaches Chromium's port without it.
///
/// Pure: messages in, messages out. UserPagesGateServer carries them. Not thread-safe.
struct UserPagesGate {
    typealias Output = DevToolsOutput

    /// The user's profile, once Chromium named it.
    private(set) var profile: String?
    /// Chromium didn't name one, so nothing can be told apart: no page is shown.
    private(set) var failed = false
    /// What the client sent before that.
    private var held: [[String: Any]] = []
    /// The user's targets, by id, with their types.
    private var targets: [String: String] = [:]
    private var sessions: Set<String> = []
    /// Whether Chromium tells of targets, and whether the client asked it to.
    private var discovers = false, clientDiscovers = false
    /// Set while the client wants to be attached to everything the filter lets through.
    private var attachFilter: [[String: Any]]?
    /// The client's setAutoAttach, answered once the targets there were are attached.
    private var waiting: (id: Int, left: Int)?
    private var listings: Set<Int> = []
    /// The gate's own commands, numbered where a client never gets to.
    private var own: [Int: Own] = [:]
    private var nextID = Self.firstOwnID
    private static let firstOwnID = 1_500_000_000

    private enum Own { case profile, discover(thenAttach: Int), attach(counts: Bool) }

    /// The first thing to send to Chromium.
    mutating func opening() -> [String: Any] { command("Target.getBrowserContexts", [:], .profile) }

    private mutating func command(_ method: String, _ params: [String: Any], _ purpose: Own) -> [String: Any] {
        nextID += 1
        own[nextID] = purpose
        return ["id": nextID, "method": method, "params": params]
    }

    // MARK: - Client to browser

    mutating func fromClient(_ message: [String: Any]) -> Output {
        guard profile != nil else {
            if !failed { held.append(message) }
            return .dropped
        }
        guard let id = message["id"] as? Int, id >= 0, id < Self.firstOwnID, let method = message["method"] as? String else { return .dropped }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let session = message["sessionId"] as? String else { return toBrowserItself(id, method, params, message) }
        guard sessions.contains(session) else { return refuse(id, session, "there is no such session") }
        return mayUse(method, params) ? .passed : refuse(id, session, "\(method) reaches beyond this page")
    }

    /// Whether a command to a page stays with the user's pages.
    private func mayUse(_ method: String, _ params: [String: Any]) -> Bool {
        let named = params["targetId"].map { ($0 as? String).map { targets[$0] != nil } ?? false }
        switch method {
        case "Target.setAutoAttach": return params["flatten"] as? Bool == true
        case "Target.detachFromTarget": return true
        case "Target.getTargetInfo", "Browser.getWindowForTarget": return named ?? true
        case "Browser.getVersion", "Browser.getWindowBounds", "Browser.setWindowBounds", "Browser.setContentsSize": return true
        default: return !method.hasPrefix("Target.") && !method.hasPrefix("Browser.")
        }
    }

    private mutating func toBrowserItself(_ id: Int, _ method: String, _ params: [String: Any], _ message: [String: Any]) -> Output {
        switch method {
        case "Browser.getVersion": return .passed
        case "Target.getBrowserContexts": return answer(id, ["browserContextIds": [String]()])
        case "Target.setDiscoverTargets":
            clientDiscovers = params["discover"] as? Bool == true
            guard clientDiscovers else { return answer(id) }
            discovers = true
            return Output(toBrowser: [TargetFilter.narrowed(message)])
        case "Target.getTargets":
            listings.insert(id)
            return Output(toBrowser: [TargetFilter.narrowed(message)])
        case "Target.setAutoAttach":
            guard params["autoAttach"] as? Bool == true else {
                attachFilter = nil
                return answer(id)
            }
            guard params["flatten"] as? Bool == true else { return refuse(id, nil, "attach with flatten") }
            attachFilter = params["filter"] as? [[String: Any]] ?? TargetFilter.standard
            guard !discovers else { return attachAll(answering: id) }
            discovers = true
            return Output(toBrowser: [command("Target.setDiscoverTargets", ["discover": true, "filter": TargetFilter.listed.map { ["type": $0] }], .discover(thenAttach: id))])
        case "Target.getTargetInfo", "Target.attachToTarget", "Target.activateTarget", "Target.closeTarget", "Target.getDevToolsTarget", "Target.openDevTools":
            guard let target = params["targetId"] as? String, targets[target] != nil else { return refuse(id, nil, "there is no such page") }
            guard method != "Target.attachToTarget" || params["flatten"] as? Bool == true else { return refuse(id, nil, "attach with flatten") }
            return .passed
        case "Target.detachFromTarget":
            guard let session = params["sessionId"] as? String, sessions.contains(session) else { return refuse(id, nil, "there is no such session") }
            return .passed
        // Among them attachToBrowserTarget, exposeDevToolsProtocol, createBrowserContext and Browser's own.
        default: return refuse(id, nil, "\(method) reaches beyond the user's pages")
        }
    }

    private mutating func attachAll(answering id: Int) -> Output {
        let wanted = targets.filter { TargetFilter.includes($0.value, attachFilter ?? []) }.keys.sorted()
        guard !wanted.isEmpty else { return answer(id) }
        waiting = (id, wanted.count)
        return Output(toBrowser: wanted.map { attach($0, counts: true) })
    }

    private mutating func attach(_ target: String, counts: Bool) -> [String: Any] {
        command("Target.attachToTarget", ["targetId": target, "flatten": true], .attach(counts: counts))
    }

    private func answer(_ id: Int, _ result: [String: Any] = [:]) -> Output { Output(toClient: [["id": id, "result": result]]) }

    private func refuse(_ id: Int, _ session: String?, _ text: String) -> Output {
        var reply: [String: Any] = ["id": id, "error": ["code": -32000, "message": "Tako: " + text]]
        reply["sessionId"] = session
        return Output(toClient: [reply])
    }

    // MARK: - Browser to client

    mutating func fromBrowser(_ message: [String: Any]) -> Output {
        if let id = message["id"] as? Int { return reply(id, message) }
        let method = message["method"] as? String, params = message["params"] as? [String: Any] ?? [:]
        if let session = message["sessionId"] as? String {
            guard sessions.contains(session) else { return .dropped }
            track(method, params)
            return .passed
        }
        switch method {
        case "Target.targetCreated", "Target.targetInfoChanged": return told(method, params)
        case "Target.targetDestroyed", "Target.targetCrashed":
            guard let target = params["targetId"] as? String, targets[target] != nil else { return .dropped }
            if method == "Target.targetDestroyed" { targets[target] = nil }
            return clientDiscovers ? .passed : .dropped
        case "Target.attachedToTarget":
            guard let target = (params["targetInfo"] as? [String: Any])?["targetId"] as? String, targets[target] != nil else { return .dropped }
            track(method, params)
            return .passed
        case "Target.detachedFromTarget":
            guard let session = params["sessionId"] as? String, sessions.contains(session) else { return .dropped }
            track(method, params)
            return .passed
        default: return .dropped
        }
    }

    private mutating func told(_ method: String?, _ params: [String: Any]) -> Output {
        guard let info = params["targetInfo"] as? [String: Any], isUsers(info), let id = info["targetId"] as? String else { return .dropped }
        let type = info["type"] as? String ?? "", isNew = targets.updateValue(type, forKey: id) == nil
        var output = Output(pass: clientDiscovers)
        // Those there from the start are attached to by setAutoAttach, which came after them.
        if isNew, let attachFilter, TargetFilter.includes(type, attachFilter), !isDiscovering { output.toBrowser = [attach(id, counts: false)] }
        return output
    }

    /// Its own first look at the targets isn't answered yet.
    private var isDiscovering: Bool { own.values.contains { if case .discover = $0 { true } else { false } } }

    private func isUsers(_ info: [String: Any]) -> Bool {
        guard let profile, let context = info["browserContextId"] as? String else { return false }
        return context == profile
    }

    private mutating func track(_ method: String?, _ params: [String: Any]) {
        guard let session = params["sessionId"] as? String else { return }
        switch method {
        // Found through one of the user's pages, or one itself.
        case "Target.attachedToTarget": sessions.insert(session)
        case "Target.detachedFromTarget": sessions.remove(session)
        default: break
        }
    }

    private mutating func reply(_ id: Int, _ message: [String: Any]) -> Output {
        let result = message["result"] as? [String: Any]
        switch own.removeValue(forKey: id) {
        case .profile:
            guard let named = result?["defaultBrowserContextId"] as? String, !named.isEmpty else {
                failed = true
                return .dropped
            }
            profile = named
            defer { held = [] }
            return held.reduce(into: Output()) { all, message in
                let output = fromClient(message)
                all.toBrowser += (output.pass ? [message] : []) + output.toBrowser
                all.toClient += output.toClient
            }
        case .discover(let client): return attachAll(answering: client)
        case .attach(let counts):
            guard counts, let waiting else { return .dropped }
            // A page that closed meanwhile can't be attached to; the others can.
            self.waiting = waiting.left > 1 ? (waiting.id, waiting.left - 1) : nil
            return waiting.left > 1 ? .dropped : answer(waiting.id)
        case nil: break
        }
        guard message["sessionId"] == nil, listings.remove(id) != nil, let infos = result?["targetInfos"] as? [[String: Any]] else { return .passed }
        return answer(id, ["targetInfos": infos.filter(isUsers)])
    }

    // MARK: - Large answers

    /// Whether this is an answer from one of the user's pages, seen without reading all of it: a
    /// screenshot is megabytes. Chromium writes the number first and the session last; a page's
    /// own text can't look like that end, as its quotes are escaped.
    func isPageAnswer(_ data: Data) -> Bool {
        guard data.starts(with: Data(#"{"id":"#.utf8)), let end = String(data: data.suffix(48), encoding: .utf8), end.hasSuffix(#""}"#) else { return false }
        let parts = end.dropLast(2).components(separatedBy: #","sessionId":""#)
        return parts.count == 2 && sessions.contains(parts[1])
    }
}
