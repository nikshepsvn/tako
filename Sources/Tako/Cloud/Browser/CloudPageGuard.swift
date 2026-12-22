import Foundation

/// Tako's own DevTools connection for one page of a cloud agent: finds it, and sets on it what must
/// hold before its first site loads and as long as it is open.
///
/// Telling pages apart by what they say (`window.__tako`) is fine for the user's own agents, but a
/// page a box chose could say anything. So a new browser first opens an empty page whose address
/// holds a random word only Tako knows, and is known by Chromium's own ids from then on.
///
/// One each, because a page chooses how long some messages about it are (a worker's name), and one
/// too long ends the connection: then that page closes, and no other's.
final class CloudPageGuard: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tako.cloud-browser.guard", qos: .userInitiated)
    // On `queue`.
    private var socket: DevToolsSocket?
    private var nextID = 0
    /// The tag of the browser each session belongs to.
    private var tags: [String: String] = [:]
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    /// The word looked for, and the ids of what shows it in its address, by type.
    private var search: (word: String, found: [String: String])?
    private var closed = false
    /// Called when the connection is lost, and with it what was set on the page.
    private let onLost: @Sendable () -> Void

    init(onLost: @escaping @Sendable () -> Void) { self.onLost = onLost }

    /// In lower case, as Tako's Chromium shows it whatever it was given.
    static func address(nonce: String) -> URL { URL(string: "about:blank#" + word(nonce))! }
    private static func word(_ nonce: String) -> String { "tako-" + nonce.lowercased() }

    /// The browser showing `address(nonce:)`, with `tag` and the rules set on its page; nil when
    /// it isn't there in time or a rule can't be set. `browser` is Chromium's DevTools address.
    /// On a busy Mac Chromium can take many seconds to make a page.
    func adopt(nonce: String, tag: String, browser: URL, within seconds: Double = 20) async -> DevToolsGate.Tab? {
        connect(browser)
        guard let tab = await find(Self.word(nonce), within: seconds) else { return nil }
        guard let session = (await call("Target.attachToTarget", ["targetId": tab.page, "flatten": true]))?["sessionId"] as? String,
              await setRules(tag: tag, session) else { return nil }
        queue.sync { tags[session] = tag }
        guard await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session) != nil,
              // The chooser would show the Mac's files. Nobody answers it, so nothing is chosen.
              await call("Page.setInterceptFileChooserDialog", ["enabled": true], session) != nil else { return nil }
        return tab
    }

    private func setRules(tag: String, _ session: String) async -> Bool {
        guard await call("Page.enable", [:], session) != nil else { return false }
        return await call("Page.addScriptToEvaluateOnNewDocument", ["source": Self.script(tag: tag), "runImmediately": true], session) != nil
    }

    /// A frame of another site runs in a process, and for DevTools is a page, of its own. It waits
    /// until the rules are set on it too; one they can't be set on never runs.
    private func attached(_ session: String, type: String?, tag: String) {
        tags[session] = tag
        Task {
            if type == "iframe" {
                guard await setRules(tag: tag, session) else { return }
                _ = await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session)
            }
            _ = await call("Runtime.runIfWaitingForDebugger", [:], session)
        }
    }

    /// Before any script of the page: its name in Tako, which the page can't change to pass for
    /// a local agent's; no WebRTC, whose connections don't go through a proxy (the profile stops
    /// those too, CefFence); and no copying, since the clipboard is the user's. What runs later uses
    /// only what it took here, and turns the command's name into text once: a page can replace
    /// every built-in function, and its own object may say "bold" first and "copy" after.
    static func script(tag: String) -> String {
        """
        (() => {
          Object.defineProperty(window, '__tako', { value: \(quoted(tag)), writable: false, configurable: false });
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) { try { delete window[name]; } catch {} }
          const refuse = () => Promise.reject(new DOMException('Not available in this browser', 'NotAllowedError'));
          if (window.Clipboard) { Object.assign(Clipboard.prototype, { write: refuse, writeText: refuse, read: refuse, readText: refuse }); }
          const { apply } = Reflect, { toLowerCase, startsWith } = String.prototype, run = Document.prototype.execCommand;
          Document.prototype.execCommand = function (name, ui, value) {
            const text = `${name}`, plain = apply(toLowerCase, text, []);
            for (let i = 0; i < 3; i++) { if (apply(startsWith, plain, [i ? i > 1 ? 'paste' : 'cut' : 'copy'])) return false; }
            return apply(run, this, [text, ui, value]);
          };
        })();
        """
    }

    private static func quoted(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Chromium tells of its pages one by one. A list of them all would hold every page's address,
    /// and a few very long ones would make it too long to take. It tells of each as it is when
    /// asked, and not of a tab whose address changed since, so it is asked again until both showed it.
    /// What it tells counts whenever it comes, also after its answer: only this page has the address.
    /// The word is enough: how the rest of the address is written is up to macOS and Chromium.
    private func find(_ word: String, within seconds: Double) async -> DevToolsGate.Tab? {
        let filter = [["type": "tab"], ["type": "page"]], clock = SuspendingClock(), end = clock.now + .seconds(seconds)
        queue.sync { search = (word, [:]) }
        defer { queue.sync { search = nil } }
        while clock.now < end, !Task.isCancelled {
            _ = await call("Target.setDiscoverTargets", ["discover": true, "filter": filter])
            _ = await call("Target.setDiscoverTargets", ["discover": false])
            let (found, isConnected) = queue.sync { (search?.found ?? [:], socket != nil) }
            if let tab = found["tab"], let page = found["page"] { return DevToolsGate.Tab(tab: tab, page: page) }
            guard isConnected else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private func noticed(_ info: [String: Any]) {
        guard let search, (info["url"] as? String)?.hasSuffix(search.word) == true, let type = info["type"] as? String, let id = info["targetId"] as? String else { return }
        self.search?.found[type] = id
    }

    // MARK: - Connection

    private func connect(_ url: URL) {
        queue.sync {
            guard socket == nil, !closed else { return }
            let socket = DevToolsSocket(url: url, queue: queue)
            socket.onText = { [weak self] in self?.received($0) }
            socket.onClose = { [weak self] in self?.lost() }
            self.socket = socket
            socket.start()
        }
    }

    /// The page closed.
    func close() {
        queue.async { [self] in
            closed = true
            socket?.close()
        }
    }

    private func call(_ method: String, _ params: [String: Any], _ session: String? = nil) async -> [String: Any]? {
        var message: [String: Any] = ["method": method, "params": params]
        message["sessionId"] = session
        nonisolated(unsafe) let unnumbered = message
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let socket else { return continuation.resume(returning: nil) }
                nextID += 1
                let id = nextID
                waiting[id] = continuation
                var message = unnumbered
                message["id"] = id
                socket.send(BridgeRouter.json(message))
                queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.waiting.removeValue(forKey: id)?.resume(returning: nil) }
            }
        }
    }

    private func received(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if message["method"] as? String == "Target.attachedToTarget", let parent = message["sessionId"] as? String, let tag = tags[parent],
           let params = message["params"] as? [String: Any], let session = params["sessionId"] as? String {
            return attached(session, type: (params["targetInfo"] as? [String: Any])?["type"] as? String, tag: tag)
        }
        if message["sessionId"] == nil, ["Target.targetCreated", "Target.targetInfoChanged"].contains(message["method"] as? String),
           let info = (message["params"] as? [String: Any])?["targetInfo"] as? [String: Any] {
            return noticed(info)
        }
        if message["method"] as? String == "Target.detachedFromTarget", let session = (message["params"] as? [String: Any])?["sessionId"] as? String {
            tags[session] = nil
        }
        guard let id = message["id"] as? Int, let continuation = waiting.removeValue(forKey: id) else { return }
        nonisolated(unsafe) let result = message["result"] as? [String: Any]
        continuation.resume(returning: result)
    }

    private func lost() {
        socket = nil
        tags = [:]
        let left = waiting.values
        waiting = [:]
        left.forEach { $0.resume(returning: nil) }
        if !closed { onLost() }
    }
}
