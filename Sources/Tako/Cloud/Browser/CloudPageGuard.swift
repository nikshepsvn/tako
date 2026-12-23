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
    /// The word looked for, and the ids of what has it in its address, by type.
    private var search: (nonce: String, found: [String: String])?
    /// The sites this page and its frames have been at, latest last, and the page's own session to ask about them.
    private var sites: [String] = [], page: String?
    private static let mostSites = 100
    private var closed = false
    /// Called when the connection is lost, and with it what was set on the page.
    private let onLost: @Sendable () -> Void

    init(onLost: @escaping @Sendable () -> Void) { self.onLost = onLost }

    /// 32 hex digits, in lower case, as Tako's Chromium shows an address whatever it was given.
    static func newNonce() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    private static let empty = "about:blank#tako-"
    /// Text all the way to Chromium and back, never a URL's: the parser behind NSURL, and behind URL
    /// before macOS 26, writes this "#" as "%23". That is another page to Chromium, and was never found.
    static func address(nonce: String) -> String { empty + nonce }

    /// The word in an address Chromium tells of, if it is one of these and nothing else.
    static func nonce(in address: String) -> String? {
        guard address.hasPrefix(empty) else { return nil }
        let word = address.dropFirst(empty.count)
        return word.utf8.count == 32 && word.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? String(word) : nil
    }

    /// Whether a URL is such a page's, however this macOS writes it.
    static func isOwn(_ url: URL) -> Bool { [empty, "about:blank%23tako-"].contains { url.absoluteString.hasPrefix($0) } }

    /// The browser showing `address(nonce:)`, with `tag` and the rules set on its page; nil when
    /// it isn't there in time or a rule can't be set. `browser` is Chromium's DevTools address.
    /// On a busy Mac Chromium can take many seconds to make a page.
    func adopt(nonce: String, tag: String, browser: URL, within seconds: Double = 20) async -> DevToolsGate.Tab? {
        connect(browser)
        guard let tab = await find(nonce, within: seconds) else { return nil }
        guard let session = (await call("Target.attachToTarget", ["targetId": tab.page, "flatten": true]))?["sessionId"] as? String,
              await setRules(tag: tag, session) else { return nil }
        queue.sync {
            tags[session] = tag
            page = session
        }
        guard await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session) != nil,
              // The chooser would show the Mac's files. Nobody answers it, so nothing is chosen.
              await call("Page.setInterceptFileChooserDialog", ["enabled": true], session) != nil else { return nil }
        return tab
    }

    /// What each of those sites stores in this box's profile, in bytes: caches, databases, files.
    func stored() async -> [String: UInt64] {
        let (sites, page) = queue.sync { (self.sites, self.page) }
        guard let page else { return [:] }
        return await withTaskGroup(of: (String, UInt64).self) { group in
            for site in sites {
                group.addTask { [self] in (site, (await call("Storage.getUsageAndQuota", ["origin": site], page))?["usage"].flatMap { $0 as? Double }.map { UInt64(max(0, $0)) } ?? 0) }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
    }

    private func visited(_ frame: [String: Any]?) {
        guard let site = frame?["securityOrigin"] as? String, site.hasPrefix("http"), site.utf8.count < 500 else { return }
        sites.removeAll { $0 == site }
        sites = sites.suffix(Self.mostSites - 1) + [site]
    }

    private func setRules(tag: String, _ session: String) async -> Bool {
        guard await call("Page.enable", [:], session) != nil,
              // A page that asks for a passkey, which takes no click, made macOS show its own window for
              // it. Now Chromium asks a key of its own instead, and there is none.
              await call("WebAuthn.enable", ["enableUI": false], session) != nil else { return false }
        return await call("Page.addScriptToEvaluateOnNewDocument", ["source": Self.script(tag: tag), "runImmediately": true], session) != nil
    }

    /// A frame of another site runs in a process, and for DevTools is a page, of its own. It waits
    /// until the rules are set on it too; one they can't be set on never runs.
    private func attached(_ session: String, type: String?, tag: String) {
        tags[session] = tag
        Task {
            // Whatever isn't a worker has a document, also what Chromium may call by a new name.
            if type?.hasSuffix("worker") != true, type?.hasSuffix("worklet") != true {
                guard await setRules(tag: tag, session) else { return }
                _ = await call("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], session)
            }
            _ = await call("Runtime.runIfWaitingForDebugger", [:], session)
        }
    }

    /// Before any script of the page: its name in Tako, which the page can't change to pass for
    /// a local agent's; no WebRTC, whose connections don't go through a proxy (the profile stops
    /// those too, CefFence); no passkeys or other sign-ins of the user's Mac, no window for a video, and
    /// no keeping the screen on (most of what else would show a window isn't there, BrowserHost); and no
    /// copying, since the clipboard is the user's. What runs later uses
    /// only what it took here, and turns the command's name into text once: a page can replace
    /// every built-in function, and its own object may say "bold" first and "copy" after.
    static func script(tag: String) -> String {
        """
        (() => {
          Object.defineProperty(window, '__tako', { value: \(quoted(tag)), writable: false, configurable: false });
          for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) { try { delete window[name]; } catch {} }
          const refuse = () => Promise.reject(new DOMException('Not available in this browser', 'NotAllowedError'));
          for (const [owner, names] of [['Clipboard', ['write', 'writeText', 'read', 'readText']], ['CredentialsContainer', ['get', 'create', 'store']],
                                        ['WakeLock', ['request']], ['HTMLVideoElement', ['requestPictureInPicture']]]) {
            if (window[owner]) { for (const name of names) { window[owner].prototype[name] = refuse; } }
          }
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
    private func find(_ nonce: String, within seconds: Double) async -> DevToolsGate.Tab? {
        let filter = [["type": "tab"], ["type": "page"]], clock = SuspendingClock(), end = clock.now + .seconds(seconds)
        queue.sync { search = (nonce, [:]) }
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
        guard let search, (info["url"] as? String).flatMap(Self.nonce(in:)) == search.nonce, let type = info["type"] as? String, let id = info["targetId"] as? String else { return }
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
        if message["method"] as? String == "Page.frameNavigated" { return visited((message["params"] as? [String: Any])?["frame"] as? [String: Any]) }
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
