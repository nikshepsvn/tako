import Foundation

/// Tako's own DevTools connection to the browsers of cloud agents: finds each one's page, and
/// sets on it what must hold before its first site loads and as long as it is open.
///
/// Telling pages apart by what they say (`window.__tako`) is fine for the user's own agents, but a
/// page a box chose could say anything. So a new browser first opens an empty page whose address
/// holds a random word only Tako knows, and is known by Chromium's own ids from then on.
final class CloudPageGuard: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.tako.cloud-browser.guard", qos: .userInitiated)
    // On `queue`.
    private var socket: DevToolsSocket?
    private var nextID = 0
    /// The tag of the browser each session belongs to.
    private var tags: [String: String] = [:]
    private var waiting: [Int: CheckedContinuation<[String: Any]?, Never>] = [:]
    /// Called when the connection is lost, and with it what was set on every page.
    private let onLost: @Sendable () -> Void

    init(onLost: @escaping @Sendable () -> Void) { self.onLost = onLost }

    /// In lower case, as Tako's Chromium shows it whatever it was given.
    static func address(nonce: String) -> URL { URL(string: "about:blank#tako-" + nonce.lowercased())! }

    /// The browser showing `address(nonce:)`, with `tag` and the rules set on its page; nil when
    /// it isn't there in time or a rule can't be set.
    func adopt(nonce: String, tag: String, port: Int) async -> DevToolsGate.Tab? {
        guard await connect(port: port) else { return nil }
        guard let tab = await find(Self.address(nonce: nonce).absoluteString) else { return nil }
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

    private func find(_ address: String) async -> DevToolsGate.Tab? {
        for _ in 0..<60 {
            let infos = (await call("Target.getTargets", ["filter": [[String: Any]()]]))?["targetInfos"] as? [[String: Any]] ?? []
            func id(_ type: String) -> String? {
                let found = infos.filter { $0["type"] as? String == type && $0["url"] as? String == address }
                return found.count == 1 ? found[0]["targetId"] as? String : nil
            }
            if let tab = id("tab"), let page = id("page") { return DevToolsGate.Tab(tab: tab, page: page) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    // MARK: - Connection

    private func connect(port: Int) async -> Bool {
        if queue.sync(execute: { socket != nil }) { return true }
        guard let url = await DevToolsSocket.browserAddress(port: port) else { return false }
        return queue.sync {
            if self.socket != nil { return true }
            let socket = DevToolsSocket(url: url, queue: queue)
            socket.onText = { [weak self] in self?.received($0) }
            socket.onClose = { [weak self] in self?.lost() }
            self.socket = socket
            socket.start()
            return true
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
        onLost()
    }
}
