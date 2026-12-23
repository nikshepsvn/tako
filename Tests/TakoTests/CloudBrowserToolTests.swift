import AppKit
import CoreGraphics
import ImageIO
import JavaScriptCore
import Network
import XCTest
@testable import Tako

/// What a cloud agent's browser tools may be asked, whose pages they reach and how much comes back.
final class CloudBrowserToolTests: XCTestCase {
    private func call(_ tool: String, _ arguments: [String: Any] = [:]) -> [String: Any] { ["name": tool, "arguments": arguments] }

    private func refusal(_ tool: String, _ arguments: [String: Any] = [:]) -> String? {
        if case .failure(let error) = CloudBrowserTools.checked(call(tool, arguments)) { return error.message }
        return nil
    }

    // MARK: - The list

    func testTheListIsTheLocalOneLessWhatNamesTheMac() throws {
        let names = Set(CloudBrowserTools.list.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["navigate_page", "take_snapshot", "take_screenshot", "click", "fill", "evaluate_script", "list_console_messages"]))
        XCTAssertTrue(names.isDisjoint(with: ["upload_file", "performance", "handle_dialog", "resize_page", "lighthouse_audit"]))
        let text = String(decoding: try JSONSerialization.data(withJSONObject: CloudBrowserTools.list), as: UTF8.self)
        for argument in ["filePath", "requestFilePath", "responseFilePath", "outputDirPath"] { XCTAssertFalse(text.contains("\"\(argument)\""), argument) }
        XCTAssertLessThan(text.utf8.count, 12_000, "every session on a box carries it")
    }

    func testACallIsHeldToTheListArgumentsIncluded() {
        XCTAssertNil(refusal("navigate_page", ["type": "url", "url": "http://localhost:3000"]))
        XCTAssertNil(refusal("evaluate_script", ["function": "() => 1"]))
        for url in ["file:///etc/passwd", " FILE:///etc/passwd", "chrome://settings", "javascript:alert(1)", "view-source:https://a.test", "data:text/html,x", "devtools://x"] {
            XCTAssertNotNil(refusal("navigate_page", ["type": "url", "url": url]), url)
            XCTAssertNotNil(refusal("new_page", ["url": url]), url)
        }
        XCTAssertNotNil(refusal("take_screenshot", ["filePath": "/tmp/x.png"]))
        XCTAssertNotNil(refusal("get_network_request", ["reqid": 1, "responseFilePath": "x"]))
        XCTAssertNotNil(refusal("upload_file", ["uid": "1", "filePath": "/etc/passwd"]))
        XCTAssertNotNil(refusal("take_heapsnapshot", ["filePath": "x"]))
        XCTAssertNotNil(refusal("click", ["uid": "1", "surprise": true]))
        for key in ["Meta+V", "Control+v", "Shift+Insert", "Control+Shift+V", "Control+Insert", "Meta+Insert", "ControlLeft+Insert", "Shift+Delete", "Control+Numpad0", "Copy", "Cut", "Alt+Paste"] {
            XCTAssertNotNil(refusal("press_key", ["key": key]), key)
        }
        for key in ["Shift+V", "Insert", "Delete", "Control+Delete", "Control+C", "Meta+X", "Numpad0"] { XCTAssertNil(refusal("press_key", ["key": key]), key) }
    }

    // MARK: - Size

    func testLongTextIsCutAndSaysSo() throws {
        let result = CloudBrowserTools.fitted(["content": [["type": "text", "text": String(repeating: "é", count: 200_000)]]], shrink: { _ in nil })
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertLessThan(text.utf8.count, CloudBrowserTools.maxText + 400)
        XCTAssertTrue(text.contains("[Cut here"))
    }

    func testScreenshotsAreMadeToFit() throws {
        let noisy = try Self.noise(width: 2600, height: 1800)
        XCTAssertGreaterThan(noisy.count, CloudBrowserTools.maxImage)
        let fitted = try XCTUnwrap(CloudBrowserImage.fitted(noisy))
        XCTAssertLessThanOrEqual(fitted.data.count, CloudBrowserTools.maxImage)
        XCTAssertEqual(fitted.type, "image/jpeg")
        XCTAssertNil(CloudBrowserImage.fitted(Data("not a picture".utf8)))
        // One that can't be made to fit is said, not sent.
        let result = CloudBrowserTools.fitted(["content": [["type": "image", "data": noisy.base64EncodedString()], ["type": "resource_link", "uri": "file:///x"]]], shrink: { _ in nil })
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content.first?["type"] as? String, "text")
    }

    private static func noise(width: Int, height: Int) throws -> Data {
        var generator = SystemRandomNumberGenerator()
        let bytes = Data((0..<width * height).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let provider = try XCTUnwrap(CGDataProvider(data: bytes as CFData))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let out = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return data as Data
    }

    func testALongAnswerIsReadOnceAndATooLongOneIsNotKept() {
        var lines = WireLines(limit: 10)
        XCTAssertEqual(lines.read(Data("one\ntw".utf8)), [Data("one".utf8)])
        XCTAssertEqual(lines.read(Data("o\n\n0123456789\n0123".utf8)), [Data("two".utf8), Data(), Data("0123456789".utf8)])
        XCTAssertEqual(lines.read(Data("4567890".utf8)), [])
        XCTAssertEqual(lines.read(Data("more of it\nnext\n".utf8)), [nil, Data("next".utf8)])

        // 32 MB in the pieces a pipe gives took 37 s when each one had the whole line searched again.
        var large = WireLines(limit: CloudBrowserHelper.longestAnswer)
        let piece = Data(repeating: 0x61, count: 65_536), started = Date()
        for _ in 0..<512 { XCTAssertEqual(large.read(piece).count, 0) }
        XCTAssertEqual(large.read(Data("\n".utf8)).first??.count, 32 << 20)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        for _ in 0..<513 { _ = large.read(piece) }
        XCTAssertEqual(large.read(Data("\n".utf8)), [nil])
    }

    func testGzipOpensAgain() throws {
        let text = Data(String(repeating: "snapshot ", count: 5_000).utf8)
        let small = try XCTUnwrap(Gzip.data(text))
        XCTAssertLessThan(small.count, text.count / 10)
        let gunzip = Process()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c"]
        XCTAssertEqual(try ChildProcess.run(gunzip, input: small, timeout: 10).output, text)
    }

    // MARK: - The gate

    private let mine = DevToolsGate.Tab(tab: "T1", page: "P1"), other = DevToolsGate.Tab(tab: "T2", page: "P2")

    /// A gate whose client is attached to its own tab as session S1.
    private func attachedGate() -> DevToolsGate {
        var gate = DevToolsGate(tabs: [mine])
        let out = gate.fromClient(["id": 1, "method": "Target.setAutoAttach", "params": ["autoAttach": true, "flatten": true]])
        XCTAssertEqual(out.toBrowser.compactMap { ($0["params"] as? [String: Any])?["targetId"] as? String }, ["T1"], "attaches to its own tab alone")
        XCTAssertFalse(out.pass, "never asks Chromium to attach to everything")
        XCTAssertTrue(gate.fromBrowser(["method": "Target.attachedToTarget", "params": ["sessionId": "S1", "targetInfo": ["targetId": "T1", "type": "tab"]]]).pass)
        let answered = gate.fromBrowser(["id": out.toBrowser[0]["id"]!, "result": ["sessionId": "S1"]])
        XCTAssertEqual(answered.toClient.first?["id"] as? Int, 1)
        return gate
    }

    func testOtherPagesDontExistBehindTheGate() {
        var gate = attachedGate()
        for method in ["Target.targetCreated", "Target.targetInfoChanged"] {
            XCTAssertFalse(gate.fromBrowser(["method": method, "params": ["targetInfo": ["targetId": "P2", "url": "https://bank.test"]]]).pass)
            XCTAssertTrue(gate.fromBrowser(["method": method, "params": ["targetInfo": ["targetId": "P1"]]]).pass)
        }
        XCTAssertFalse(gate.fromBrowser(["method": "Target.attachedToTarget", "params": ["sessionId": "S2", "targetInfo": ["targetId": "T2"]]]).pass)
        XCTAssertFalse(gate.fromBrowser(["method": "Page.loadEventFired", "sessionId": "S2"]).pass)
        XCTAssertFalse(gate.fromClient(["id": 5, "method": "Runtime.evaluate", "sessionId": "S2", "params": ["expression": "1"]]).pass)
        for method in ["Target.attachToTarget", "Target.getTargetInfo"] {
            XCTAssertFalse(gate.fromClient(["id": 6, "method": method, "params": ["targetId": "P2", "flatten": true]]).pass, method)
        }
        XCTAssertEqual(gate.fromClient(["id": 7, "method": "Target.getTargets"]).toBrowser.count, 1)
        // A page of any box names its workers, at any length: Chromium isn't asked about those.
        let asked = gate.fromClient(["id": 8, "method": "Target.setDiscoverTargets", "params": ["discover": true, "filter": [[String: Any]()]]]).toBrowser.first
        let kinds = ((asked?["params"] as? [String: Any])?["filter"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
        XCTAssertEqual(kinds, ["browser", "tab", "page", "iframe", "service_worker"])
        let listed = gate.fromBrowser(["id": 7, "result": ["targetInfos": [["targetId": "P1"], ["targetId": "P2"]]]])
        let infos = (listed.toClient.first?["result"] as? [String: Any])?["targetInfos"] as? [[String: Any]]
        XCTAssertEqual(infos?.compactMap { $0["targetId"] as? String }, ["P1"])
    }

    func testCommandsBeyondThePageAreRefused() {
        var gate = attachedGate()
        for method in ["Browser.setDownloadBehavior", "Browser.close", "Target.createTarget", "Target.closeTarget", "Target.exposeDevToolsProtocol", "Storage.getCookies",
                       "SystemInfo.getInfo", "Tracing.start", "Target.createBrowserContext"] {
            XCTAssertFalse(gate.fromClient(["id": 10, "method": method, "params": [:]]).pass, method)
        }
        for (method, params) in [
            ("DOM.setFileInputFiles", ["files": ["/etc/passwd"]]), ("Page.setDownloadBehavior", [:]), ("Page.setInterceptFileChooserDialog", ["enabled": false]),
            ("Page.navigate", ["url": "file:///etc/passwd"]), ("Network.loadNetworkResource", [:]), ("IO.read", [:]), ("Storage.getCookies", [:]), ("Browser.close", [:]),
            ("Input.dispatchKeyEvent", ["key": "a", "commands": ["paste"]]), ("Input.dispatchKeyEvent", ["key": "v", "modifiers": 4]),
            ("Input.dispatchDragEvent", ["data": ["files": ["/etc/passwd"]]]), ("Target.attachToTarget", ["targetId": "P2"]), ("Something.new", [:]),
        ] as [(String, [String: Any])] {
            let out = gate.fromClient(["id": 11, "method": method, "sessionId": "S1", "params": params])
            XCTAssertFalse(out.pass, method)
            XCTAssertNotNil(out.toClient.first?["error"], method)
        }
        for (method, params) in [("Page.navigate", ["url": "http://localhost:3000"]), ("Runtime.evaluate", ["expression": "1"]), ("Input.dispatchKeyEvent", ["key": "v"])] as [(String, [String: Any])] {
            XCTAssertTrue(gate.fromClient(["id": 12, "method": method, "sessionId": "S1", "params": params]).pass, method)
        }
    }

    /// Control-Insert copied and Shift-Delete cut, past the page's guard: a box could fill the user's
    /// clipboard. Chromium goes by the number, whatever name comes with it, or by the name alone.
    func testNoKeyCopiesCutsOrPastes() {
        var gate = attachedGate()
        func passes(_ params: [String: Any]) -> Bool {
            gate.fromClient(["id": 20, "method": "Input.dispatchKeyEvent", "sessionId": "S1", "params": params.merging(["type": "rawKeyDown"]) { $1 }]).pass
        }
        for (number, modifiers) in [(45, 2), (45, 8), (45, 4), (46, 8), (46, 9), (86, 4)] {
            XCTAssertFalse(passes(["key": "a", "code": "KeyA", "windowsVirtualKeyCode": number, "modifiers": modifiers]), "\(number) with \(modifiers)")
        }
        for name in ["Copy", "Cut", "Paste"] { XCTAssertFalse(passes(["key": name]), name) }
        XCTAssertFalse(passes(["key": "Insert", "modifiers": 2]))
        XCTAssertFalse(passes(["windowsVirtualKeyCode": 45, "modifiers": "2"]), "what can't be read isn't let through")
        for params in [["windowsVirtualKeyCode": 45], ["windowsVirtualKeyCode": 46, "modifiers": 2], ["windowsVirtualKeyCode": 67, "key": "c", "modifiers": 4],
                       ["windowsVirtualKeyCode": 86, "key": "V", "modifiers": 8]] as [[String: Any]] { XCTAssertTrue(passes(params), "\(params)") }
    }

    func testAPageCantSpeakForTheBrowserInItsPlace() {
        // The gate's own numbers can't be taken by the client.
        var gate = attachedGate()
        XCTAssertFalse(gate.fromClient(["id": 1_500_000_001, "method": "Runtime.evaluate", "sessionId": "S1"]).pass)
        // A tab opened later is attached at once.
        XCTAssertEqual((gate.add(other).toBrowser.first?["params"] as? [String: Any])?["targetId"] as? String, "T2")
    }

    func testAPageGetsNoCopyByAnyNameOrBorrowedFunction() throws {
        let page = try XCTUnwrap(JSContext())
        page.evaluateScript("""
        var window = globalThis, ran = [];
        class Document {} class Clipboard {}
        Document.prototype.execCommand = function (name, ui, value) { ran.push(`${name}${value ?? ''}`); return true; };
        var document = new Document();
        """)
        page.evaluateScript(CloudPageGuard.script(tag: "cloud:x"))
        XCTAssertNil(page.exception)
        page.evaluateScript("""
        document.execCommand('copy'); document.execCommand('CuT'); document.execCommand('pasteAndMatchStyle');
        let n = 0;
        document.execCommand({ toString: () => n++ ? 'copy' : 'bold' });
        // Its own versions of what the check could call.
        let real;
        const { call } = Function.prototype;
        Function.prototype.call = Function.prototype.apply = Reflect.apply = function () { real = this; };
        RegExp.prototype.test = RegExp.prototype.exec = String.prototype.startsWith = () => false;
        String.prototype.toLowerCase = () => 'bold'; globalThis.String = () => 'bold';
        Array.prototype[Symbol.iterator] = function* () { real = this; };
        document.execCommand('copy'); document.execCommand('foreColor', false, 'red');
        """)
        XCTAssertNil(page.exception)
        XCTAssertEqual(page.evaluateScript("ran.join()")?.toString(), "bold,foreColorred")
        XCTAssertEqual(page.evaluateScript("typeof real")?.toString(), "undefined")
        XCTAssertEqual(page.evaluateScript("window.__tako = 'alpha'; window.__tako")?.toString(), "cloud:x")
    }

    /// A page showed macOS's window for passkeys with one call, without a click.
    func testAPageCantAskForTheMacsPasskeysOrKeepItAwake() throws {
        let page = try XCTUnwrap(JSContext())
        page.evaluateScript("""
        var window = globalThis, asked = [], said = [];
        class DOMException { constructor(text, name) { this.name = name; } } class Document {}
        const real = (name) => function () { asked.push(name); };
        class CredentialsContainer {} class WakeLock {} class HTMLVideoElement {}
        Object.assign(CredentialsContainer.prototype, { get: real('get'), create: real('create'), store: real('store') });
        WakeLock.prototype.request = real('request'); HTMLVideoElement.prototype.requestPictureInPicture = real('window');
        Object.assign(window, { CredentialsContainer, WakeLock, HTMLVideoElement });
        """)
        page.evaluateScript(CloudPageGuard.script(tag: "cloud:x"))
        XCTAssertNil(page.exception)
        page.evaluateScript("""
        for (const [owner, name] of [[CredentialsContainer, 'get'], [CredentialsContainer, 'create'], [CredentialsContainer, 'store'],
                                     [WakeLock, 'request'], [HTMLVideoElement, 'requestPictureInPicture']]) {
          new owner()[name]({ publicKey: {} })?.catch((e) => said.push(e.name));
          delete owner.prototype[name];
          try { new owner()[name](); } catch {}
        }
        """)
        XCTAssertEqual(page.evaluateScript("asked.join()")?.toString(), "", "also once the page took the refusals away")
        XCTAssertEqual(page.evaluateScript("said.length")?.toInt32(), 5)
    }

    fileprivate static let a = String(repeating: "a", count: 32), b = String(repeating: "b", count: 32)

    /// A worker with a name of 70 MB, on one box: Chromium tells of it in one message, past what a
    /// connection takes.
    func testAPageThatBreaksItsGuardBreaksNoOther() async throws {
        let chromium = try StubChromium()
        defer { chromium.stop() }
        let browser = try await chromium.start()
        let oneLost = OnceFlag(), otherLost = OnceFlag()
        let one = CloudPageGuard { _ = oneLost.take() }, other = CloudPageGuard { _ = otherLost.take() }
        defer { one.close() }
        let first = await one.adopt(nonce: Self.a, tag: "cloud:a", browser: browser), second = await other.adopt(nonce: Self.b, tag: "cloud:b", browser: browser)
        XCTAssertEqual(first, .init(tab: "tab-a", page: "page-a"), chromium.summary)
        XCTAssertEqual(second, .init(tab: "tab-b", page: "page-b"), chromium.summary)
        XCTAssertFalse(chromium.methods.contains("Target.getTargets"), "a list of every page's address has no limit")

        chromium.announceWorker(named: String(repeating: "x", count: 70_000_000), on: "page-a")
        for _ in 0..<200 where chromium.openCount > 1 { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(oneLost.take(), "its own page closes")
        XCTAssertTrue(otherLost.take(), "the other box's stays")
        other.close()
        for _ in 0..<100 where chromium.openCount > 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(chromium.openCount, 0, "a closed page keeps no connection")
    }

    /// What finding a page rests on, piece by piece: its address, and that no message is lost.
    func testAnEmptyPagesAddressAndTheNewsOfItArrive() async throws {
        let made = CloudPageGuard.newNonce(), address = CloudPageGuard.address(nonce: made)
        XCTAssertEqual(CloudPageGuard.nonce(in: address), made)
        XCTAssertEqual(CloudPageGuard.address(nonce: Self.a), "about:blank#tako-" + Self.a)
        for other in ["about:blank%23tako-" + Self.a, "about:blank#tako-" + Self.a + "a", "about:blank#tako-" + String(Self.a.dropLast()),
                      "about:blank#tako-" + String(repeating: "g", count: 32), "http://x/about:blank#tako-" + Self.a, "about:blank?#tako-" + Self.a, "about:blank", ""] {
            XCTAssertNil(CloudPageGuard.nonce(in: other), other)
        }
        // How macOS 15 writes it: still Tako's own empty page to the address bar.
        for written in [address, "about:blank%23tako-" + made] { XCTAssertEqual(URL(string: written).map(CloudPageGuard.isOwn), true, written) }
        XCTAssertEqual(URL(string: "about:blank").map(CloudPageGuard.isOwn), false)
        print("NOTE a page's address as a URL writes it here: \(URL(string: CloudPageGuard.address(nonce: "a"))?.absoluteString ?? "none")")
        let chromium = try StubChromium(), browser = try await chromium.start(), heard = Held<[String]>(), queue = DispatchQueue(label: "heard")
        defer { chromium.stop() }
        let socket = DevToolsSocket(url: browser, queue: queue)
        socket.onText = { heard.value = (heard.value ?? []) + [String(decoding: $0, as: UTF8.self)] }
        queue.async {
            socket.start()
            socket.send(Data(#"{"id":1,"method":"Target.setDiscoverTargets","params":{"discover":true}}"#.utf8))
        }
        for _ in 0..<100 where (heard.value?.count ?? 0) < 5 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(heard.value?.filter { $0.contains("Target.targetCreated") }.count, 4, "\(heard.value ?? [])")
        socket.close()
    }

    /// Chromium answers before it tells of a page that is being made, and a busy Mac makes one late.
    func testAPageIsFoundInWhateverOrderChromiumTellsOfIt() async throws {
        for order in [StubChromium.Order.afterTheAnswer, .oneAtATime, .onceMade(after: 7)] {
            let chromium = try StubChromium(order)
            defer { chromium.stop() }
            let browser = try await chromium.start()
            let one = CloudPageGuard {}, other = CloudPageGuard {}
            async let first = one.adopt(nonce: Self.a, tag: "cloud:a", browser: browser)
            async let second = other.adopt(nonce: Self.b, tag: "cloud:b", browser: browser)
            let tabs = await [first, second]
            XCTAssertEqual(tabs, [.init(tab: "tab-a", page: "page-a"), .init(tab: "tab-b", page: "page-b")], "\(order): \(chromium.summary)")
            one.close()
            other.close()
        }
    }

    /// A page that isn't there, or that a rule can't be set on, is nobody's.
    func testAPageWithoutAllItsRulesIsntTaken() async throws {
        let never = try StubChromium(.never)
        defer { never.stop() }
        let lost = CloudPageGuard {}, address = try await never.start()
        let missing = await lost.adopt(nonce: Self.a, tag: "cloud:a", browser: address, within: 0.5)
        XCTAssertNil(missing)
        XCTAssertFalse(never.methods.contains("Target.attachToTarget"))
        lost.close()
        for rule in ["Target.attachToTarget", "Page.enable", "WebAuthn.enable", "Page.addScriptToEvaluateOnNewDocument", "Target.setAutoAttach", "Page.setInterceptFileChooserDialog"] {
            let chromium = try StubChromium(refusing: rule)
            defer { chromium.stop() }
            let one = CloudPageGuard {}, browser = try await chromium.start()
            let tab = await one.adopt(nonce: Self.a, tag: "cloud:a", browser: browser)
            XCTAssertNil(tab, rule)
            XCTAssertTrue(chromium.methods.contains(rule), chromium.summary)
            one.close()
        }
    }

    func testASandboxedHelperReachesItsGateAlone() {
        let profile = CloudBrowserHelper.sandbox(.init(node: "/opt/node/bin/node", script: "/x/node_modules/chrome-devtools-mcp/build/a.js"), gate: 5000)
        XCTAssertTrue(profile.contains("(deny network*)\n(allow network-outbound (remote tcp \"localhost:5000\"))"))
        XCTAssertTrue(profile.contains("(subpath \"/x/node_modules\") (subpath \"/opt/node\")"))
        XCTAssertTrue(CloudBrowserHelper.arguments.contains("--no-source-maps"), "it would fetch them from this Mac itself")
    }

    /// What a taken-over helper could still do to the user's other programs, asked of the real sandbox.
    func testASandboxedHelperStopsNoOtherProgram() throws {
        func run(_ path: String, _ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }
        let victim = try run("/bin/sleep", ["30"])
        defer { victim.terminate() }
        let profile = CloudBrowserHelper.sandbox(.init(node: "/bin/node", script: "/x/a.js"), gate: 5000)
        // The shell's own kill: nothing is forked.
        let sender = try run("/usr/bin/sandbox-exec", ["-p", profile, "/bin/sh", "-c", "kill -0 $$ && ! kill -TERM \(victim.processIdentifier)"])
        sender.waitUntilExit()
        XCTAssertEqual(sender.terminationStatus, 0, "it may signal itself, and no other")
        XCTAssertTrue(victim.isRunning)
    }

    /// A page can log faster than the browser tools read. What they haven't taken must wait in
    /// Chromium: kept here it grew Tako by hundreds of megabytes a minute.
    func testALaggingHelperHoldsUpItsPageNotTakosMemory() async throws {
        let chromium = try StubChromium(), browser = try await chromium.start()
        defer { chromium.stop() }
        let gate = DevToolsGateServer(tabs: [.init(tab: "tab-a", page: "page-a")], browser: browser)
        defer { gate.close() }
        let port = await gate.start() ?? 0
        let parameters = DevToolsSocket.parameters { $0.setAdditionalHeaders([(DevToolsGateServer.secretHeader, gate.secret)]) }
        let queue = DispatchQueue(label: "helper"), helper = DevToolsSocket(NWConnection(to: .url(try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/"))), using: parameters), queue: queue)
        // It takes the first line and is busy with it from then on.
        let isStuck = DispatchSemaphore(value: 0)
        helper.onText = { if $0.count > 10_000 { isStuck.wait(); isStuck.signal() } }
        chromium.floods = true
        helper.start()
        queue.async { helper.send(Data(#"{"id":1,"method":"Target.setAutoAttach","params":{}}"#.utf8)) }
        defer { isStuck.signal(); helper.close() }
        try await Task.sleep(nanoseconds: 4_000_000_000)
        XCTAssertGreaterThan(chromium.flooded, 100_000, chromium.summary)
        XCTAssertLessThan(chromium.flooded, 24 << 20, "taken from Chromium for a helper that reads nothing")
    }

    /// Someone who takes the connection and never reads, or not after some pieces, one every tenth of a second.
    private func deafEnd(_ queue: DispatchQueue, takes: Int = 0) async throws -> (listener: NWListener, url: URL) {
        @Sendable func take(_ left: Int, from connection: NWConnection) {
            guard left > 0 else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { _, _, _, _ in
                queue.asyncAfter(deadline: .now() + 0.1) { take(left - 1, from: connection) }
            }
        }
        let listener = try NWListener(using: DevToolsSocket.parameters()), taken = Held<NWConnection>()
        listener.newConnectionHandler = { connection in
            taken.value = connection
            connection.start(queue: queue)
            take(takes, from: connection)
        }
        listener.start(queue: queue)
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        return (listener, try XCTUnwrap(URL(string: "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)/")))
    }

    /// Chromium holds what a stuck helper doesn't take, up to hundreds of megabytes, until its connection ends.
    func testAHelperThatTakesNothingForLongIsGivenUp() async throws {
        let chromium = try StubChromium(), queue = DispatchQueue(label: "both"), address = try await chromium.start(), deaf = try await deafEnd(queue)
        defer { chromium.stop(); deaf.listener.cancel() }
        chromium.floods = true
        let upstream = DevToolsSocket(url: address, queue: queue), client = DevToolsSocket(url: deaf.url, queue: queue), ended = Held<Bool>()
        upstream.feeds = client
        upstream.patience = 0.5
        upstream.onText = { client.send($0) }
        client.onClose = { ended.value = true }
        queue.async {
            client.start()
            upstream.start()
            upstream.send(Data(#"{"id":1,"method":"Target.attachToTarget","params":{"targetId":"tab-a"}}"#.utf8))
        }
        for _ in 0..<100 where ended.value == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(ended.value, true, chromium.summary)
        upstream.close()
    }

    func testAHelperThatStopsTakingAfterALittleIsGivenUpToo() async throws {
        let chromium = try StubChromium(), queue = DispatchQueue(label: "both"), address = try await chromium.start(), slow = try await deafEnd(queue, takes: 12)
        defer { chromium.stop(); slow.listener.cancel() }
        chromium.floods = true
        let upstream = DevToolsSocket(url: address, queue: queue), client = DevToolsSocket(url: slow.url, queue: queue), ended = Held<Bool>()
        upstream.feeds = client
        upstream.patience = 1.5
        // Large ones, so that a few taken don't end the pause.
        let large = Data(count: 2 << 20)
        upstream.onText = { _ in client.send(large); client.send(large); client.send(large) }
        client.onClose = { ended.value = true }
        queue.async {
            client.start()
            upstream.start()
            upstream.send(Data(#"{"id":1,"method":"Target.attachToTarget","params":{"targetId":"tab-a"}}"#.utf8))
        }
        for _ in 0..<160 where ended.value == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(ended.value, true, chromium.summary)
        upstream.close()
    }

    func testAConnectionNobodyReadsEndsAtItsLimit() async throws {
        let queue = DispatchQueue(label: "end"), deaf = try await deafEnd(queue)
        defer { deaf.listener.cancel() }
        let socket = DevToolsSocket(url: deaf.url, queue: queue)
        let ended = Held<Bool>()
        socket.onClose = { ended.value = true }
        queue.async {
            socket.start()
            for _ in 0..<120 { socket.send(Data(count: 1 << 20)) }
        }
        for _ in 0..<100 where ended.value == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(ended.value, true, "120 MB wait for someone who reads nothing")
    }

    /// chrome-devtools-mcp saves a picture of 2 MB or more to its temporary folder and answers with
    /// the path: a box could fill the disk with them, and an agent got a path instead of its picture.
    func testALargeScreenshotComesBackAndLeavesNoFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tako-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The server's own way with a picture and its size, in Perl: this Mac may have no Node.
        let script = folder.appendingPathComponent("server.pl")
        try Data(#"""
        $| = 1;
        my $bytes = 0;
        sub text { '"content":[{"type":"text","text":"' . $_[0] . '"}]' }
        while (<STDIN>) {
            my ($id) = /"id":(\d+)/ or next;
            my ($quality) = /"quality":(\d+)/;
            my $answer = text($bytes);
            if (/take_screenshot/ && (/"png"/ || $quality > 30)) {
                my $dir = "$ENV{TMPDIR}/chrome-devtools-mcp-$id";
                if (mkdir $dir) {
                    open my $out, ">", "$dir/screenshot.png"; print $out "x" x 3_000_000; close $out;
                    $bytes += -s "$dir/screenshot.png";
                    $answer = text("Saved screenshot to $dir/screenshot.png.");
                } else {
                    $answer = '"isError":true,' . text("EPERM: operation not permitted, mkdtemp '$dir'");
                }
            } elsif (/take_screenshot/) {
                $answer = '"content":[{"type":"image","data":"AAAA","mimeType":"image/jpeg"}]';
            }
            print qq({"jsonrpc":"2.0","id":$id,"result":{$answer}}\n);
        }
        """#.utf8).write(to: script)
        let helper = CloudBrowserHelper(gate: DevToolsGateServer(tabs: [], browser: try XCTUnwrap(URL(string: "ws://127.0.0.1:1/"))))
        defer { helper.stop() }
        let started = try await helper.start(.init(node: "/usr/bin/perl", script: XCTUnwrap(realpath(script.path, nil).map { String(cString: $0) })))
        XCTAssertTrue(started)
        for _ in 0..<3 {
            let shot = try await helper.call("take_screenshot", ["format": "png"], seconds: 20)
            XCTAssertEqual((shot["content"] as? [[String: Any]])?.first?["type"] as? String, "image", "\(shot)")
        }
        let written = CloudBrowserAgent.words(try await helper.call("bytes_written", [:], seconds: 20))
        XCTAssertEqual(written, "0", "bytes on the disk")
    }

    /// Its server lived on without the gate, and every call failed until nobody had called for five minutes.
    func testAHelperGoesWithItsGate() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tako-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Says where its gate is.
        let script = folder.appendingPathComponent("server.pl")
        try Data(#"""
        $| = 1;
        my ($gate) = "@ARGV" =~ m{(ws://127\.0\.0\.1:\d+/)};
        while (<STDIN>) { print qq({"jsonrpc":"2.0","id":$1,"result":{"content":[{"type":"text","text":"$gate"}]}}\n) if /"id":(\d+)/; }
        """#.utf8).write(to: script)
        let program = CloudBrowserHelper.Program(node: "/usr/bin/perl", script: try XCTUnwrap(realpath(script.path, nil).map { String(cString: $0) }))
        for isTooLong in [true, false] {
            let chromium = try StubChromium(), browser = try await chromium.start()
            defer { chromium.stop() }
            let helper = CloudBrowserHelper(gate: DevToolsGateServer(tabs: [.init(tab: "tab-a", page: "page-a")], browser: browser))
            defer { helper.stop() }
            let started = await helper.start(program)
            XCTAssertTrue(started)
            let address = CloudBrowserAgent.words(try await helper.call("where", [:], seconds: 20))
            let parameters = DevToolsSocket.parameters { $0.setAdditionalHeaders([(DevToolsGateServer.secretHeader, helper.gate.secret)]) }
            let queue = DispatchQueue(label: "server"), server = DevToolsSocket(NWConnection(to: .url(try XCTUnwrap(URL(string: address))), using: parameters), queue: queue)
            queue.async {
                server.start()
                server.send(Data(#"{"id":1,"method":"Target.attachToTarget","params":{"targetId":"page-a","flatten":true}}"#.utf8))
            }
            for _ in 0..<100 where !chromium.methods.contains("Target.attachToTarget") { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertTrue(helper.isRunning, chromium.summary)
            if isTooLong { chromium.announceWorker(named: String(repeating: "x", count: 70_000_000), on: "page-a") } else { chromium.stop() }
            for _ in 0..<100 where helper.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertFalse(helper.isRunning, isTooLong ? "a message too long to take" : "Chromium ended")
            server.close()
        }
    }

    /// The package npx fetches runs with what a box sends it, on this Mac.
    func testTheBrowserToolsRunOnlyAsTheFilesTakoKnows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tako-npx-" + UUID().uuidString), bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("npm/_npx"), package = cache.appendingPathComponent("abc/node_modules/chrome-devtools-mcp")
        func program(_ name: String, _ body: String) throws {
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: bin.appendingPathComponent(name))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent(name).path)
        }
        try program("node", "echo /bin/sh")
        // npx as far as Tako uses it: it puts the package where it belongs.
        try program("npx", """
        /usr/bin/env > "\(root.path)/environment"; echo "$@" > "\(root.path)/arguments"
        /bin/mkdir -p "\(package.path)/build"
        echo '{"version":"\(chromeDevtoolsMCP.split(separator: "@").last ?? "")","bin":"build/server.js"}' > "\(package.path)/package.json"
        echo '// server' > "\(package.path)/build/server.js"
        """)
        setenv("TAKO_TEST_TOKEN", "secret", 1)
        defer { unsetenv("TAKO_TEST_TOKEN") }
        func locate(_ hash: String) -> String? {
            guard case .success(let found) = CloudBrowserProgram.locate(node: nil, folders: [bin.path], cache: cache, hash: hash) else { return nil }
            return found.script
        }
        XCTAssertNil(locate("0"), "another package under the same name")
        let environment = try String(contentsOf: root.appendingPathComponent("environment"), encoding: .utf8)
        XCTAssertFalse(environment.contains("TAKO_TEST_TOKEN"), environment)
        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"), encoding: .utf8)
        XCTAssertTrue(arguments.hasSuffix(" -- true\n"), "npx fetches it and runs nothing of it: \(arguments)")

        let hash = try XCTUnwrap(CloudBrowserProgram.digest(of: package.path))
        XCTAssertEqual(locate(hash), package.appendingPathComponent("build/server.js").path)
        let extra = package.appendingPathComponent("build/extra.js")
        try Data().write(to: extra)
        XCTAssertNil(locate(hash), "a file more")
        try FileManager.default.removeItem(at: extra)
        XCTAssertNotNil(locate(hash))
        try Data("// other".utf8).write(to: package.appendingPathComponent("build/server.js"))
        XCTAssertNil(locate(hash), "changed after it was found")
    }

    // MARK: - The route

    func testListingToolsStartsNothing() async throws {
        let hosts = StubHosts()
        let server = CloudBrowserServer { hosts.host($0) }
        let agent = UUID()
        let hello = await server.answer(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], agent: agent)
        XCTAssertEqual((hello?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        let list = await server.answer(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], agent: agent)
        XCTAssertEqual(((list?["result"] as? [String: Any])?["tools"] as? [Any])?.count, CloudBrowserTools.list.count)
        XCTAssertEqual(hosts.host(agent).opened, 0)
    }

    func testEachAgentGetsItsOwnPagesAndNumbers() async throws {
        let hosts = StubHosts()
        let server = CloudBrowserServer { hosts.host($0) }
        let one = UUID(), two = UUID()
        func ask(_ agent: UUID, _ tool: String, _ arguments: [String: Any] = [:]) async -> String {
            let message: [String: Any] = ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": call(tool, arguments)]
            let reply = await server.answer(message, agent: agent)
            return CloudBrowserAgent.words(reply?["result"] as? [String: Any] ?? [:])
        }
        let first = await ask(one, "take_snapshot"), second = await ask(two, "take_snapshot")
        XCTAssertEqual(first, "take_snapshot on \(hosts.host(one).all[0].target.page)")
        XCTAssertEqual(second, "take_snapshot on \(hosts.host(two).all[0].target.page)")

        _ = await ask(one, "new_page", ["url": "https://a.test"])
        let current = await ask(one, "click", ["uid": "1"])
        XCTAssertEqual(current, "click on \(hosts.host(one).all[1].target.page)", "the new page is the current one")
        let named = await ask(one, "click", ["uid": "1", "pageId": 1])
        XCTAssertEqual(named, "click on \(hosts.host(one).all[0].target.page)")
        let unknown = await ask(two, "click", ["uid": "1", "pageId": 2])
        XCTAssertTrue(unknown.contains("you have no page 2"), unknown)
        let kept = await ask(one, "close_page", ["pageId": 1])
        XCTAssertTrue(kept.contains("stays open"), kept)
        let closed = await ask(one, "close_page", ["pageId": 2])
        XCTAssertTrue(closed.contains("Closed."), closed)
    }

    func testRefusalsAndDialogsAreTold() async {
        let hosts = StubHosts()
        let agent = CloudBrowserAgent(host: hosts.host(UUID()))
        let text = CloudBrowserAgent.words(await agent.call(call("navigate_page", ["type": "url", "url": "http://192.168.1.1"])))
        XCTAssertTrue(text.contains("was not opened"), text)
        XCTAssertTrue(text.contains("alert \"hi\""), text)
        XCTAssertFalse(text.contains("## Pages"), "the helper's page numbers aren't the agent's")
    }

    func testAHelperThatDiedIsReplaced() async {
        let hosts = StubHosts()
        let host = hosts.host(UUID())
        let agent = CloudBrowserAgent(host: host)
        _ = await agent.call(call("take_snapshot"))
        host.helper?.dies = true
        let failed = await agent.call(call("take_snapshot"))
        XCTAssertEqual(failed["isError"] as? Bool, true)
        let again = await agent.call(call("take_snapshot"))
        XCTAssertNil(again["isError"])
        XCTAssertEqual(host.started, 2)
    }
}

/// The box's side of the bridge: who gets in, and that the route answers.
@MainActor
final class CloudBrowserRouteTests: XCTestCase {
    func testOnlyALiveCloudAgentReachesTheBrowserRoute() async throws {
        TestSecret.install()
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let cloud = TerminalSession(spec: spec, resume: false)
        let local = TerminalSession(spec: LaunchSpec(label: "web", kind: .claude, cwd: "/workspace/atlas"), resume: false)
        CloudRegistry.add(cloud.id, project: "atlas")
        defer { CloudRegistry.remove(cloud.id) }
        let store = SessionStore(previewSessions: [cloud, local], previewLayout: .grid)
        let bridge = BridgeRouter(store: store)
        let server = HookServer(router: { bridge.route($0, session: $1, connection: $2) }) { _, _, _, _ in }
        try server.start()
        defer { server.stop() }

        func post(_ session: UUID, _ token: String, origin: String? = nil) async throws -> (Int, Data) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port!)/browser")!, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue(session.uuidString, forHTTPHeaderField: "X-HT-Session")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
            request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        let token = HookServer.remoteToken(for: cloud.id.uuidString)
        let (status, data) = try await post(cloud.id, token)
        XCTAssertEqual(status, 200)
        // Gzipped for a client that takes it, which URLSession opens.
        let reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(((reply["result"] as? [String: Any])?["tools"] as? [Any])?.count, CloudBrowserTools.list.count)
        let refused = [try await post(cloud.id, "nonsense").0, try await post(local.id, HookServer.token(for: local.id.uuidString)).0,
                       try await post(cloud.id, token, origin: "https://evil.test").0]
        XCTAssertEqual(refused, [401, 401, 403])
    }

    /// A page can look like anything, also like one of the user's own browsers.
    func testACloudBrowserSaysWhoseItIsWhateverItsPageShows() throws {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let agent = TerminalSession(spec: spec, resume: false)
        let store = SessionStore(previewSessions: [agent], previewLayout: .grid), before = TerminalSessionFactory.store
        TerminalSessionFactory.store = store
        defer { TerminalSessionFactory.store = before }
        let browser = store.openCloudBrowser(for: agent, url: nil), own = store.openBrowser()
        XCTAssertEqual(TileHeaderSnapshot(session: browser).cloudMark, "Cloud · @api")
        XCTAssertNil(TileHeaderSnapshot(session: own).cloudMark)
        let surface = try XCTUnwrap(browser.surface as? BrowserSurfaceView)
        surface.model.url = URL(string: "https://bank.test")
        surface.onNavigate?(surface.model.url, "Your own browser")
        XCTAssertEqual(browser.cloudMark, "Cloud · @api")
        _ = store.rename(agent, to: "a-name-far-too-long-for-a-narrow-tile")
        XCTAssertEqual(TileHeaderSnapshot(session: browser).cloudMark, "Cloud · @a-name-far-too-long…")
        XCTAssertEqual(CloudMark.text(owner: UUID(), in: store), "Cloud", "its agent is gone")
    }

    func testTheUsersBrowsersAreNeverACloudAgents() {
        var spec = LaunchSpec(label: "api", kind: .claude, cwd: "/workspace/atlas")
        spec.cloud = true
        let agent = TerminalSession(spec: spec, resume: false)
        let store = SessionStore(previewSessions: [agent], previewLayout: .grid)
        store.select(agent)
        XCTAssertNil(store.openBrowser().spec.owner, "one the user opens beside it stays the user's")
        XCTAssertTrue(store.cloudBrowsers(of: agent).isEmpty)
    }

    /// A project set to the cloud marks everything launched in it, the user's browsers too.
    func testOnlyABrowserOpenedForACloudAgentIsFenced() {
        let store = SessionStore(previewSessions: [], previewLayout: .grid), before = TerminalSessionFactory.store
        TerminalSessionFactory.store = store
        defer { TerminalSessionFactory.store = before }
        var spec = LaunchSpec(label: "docs", kind: .browser, cwd: "/workspace/atlas")
        spec.cloud = true
        XCTAssertNil((TerminalSessionFactory.makeSurface(spec: spec) as? BrowserSurfaceView)?.cloudPage)
        spec.fenced = true
        XCTAssertNotNil((TerminalSessionFactory.makeSurface(spec: spec) as? BrowserSurfaceView)?.cloudPage)
    }

    /// The ten minutes until a hidden page closes ran from when it was shown.
    func testAPageIsUnusedOnlyFromWhenItWasHidden() async throws {
        let store = SessionStore(previewSessions: [], previewLayout: .grid), tile = NSView()
        let surface = BrowserSurfaceView(url: nil, label: "bravo", store: store, cloudPage: CloudBrowserPage(session: UUID(), owner: UUID(), url: nil))
        tile.addSubview(surface)
        let shown = surface.lastUsedAt
        try await Task.sleep(for: .milliseconds(50))
        tile.isHidden = true
        XCTAssertGreaterThan(surface.lastUsedAt.timeIntervalSince(shown), 0.04)
        let hidden = surface.lastUsedAt
        try await Task.sleep(for: .milliseconds(50))
        tile.isHidden = false
        XCTAssertEqual(surface.lastUsedAt, hidden)
    }

    func testACloudBrowserWithoutItsBoxStaysShut() async {
        let page = CloudBrowserPage(session: UUID(), owner: UUID(), url: URL(string: "https://a.test"))
        let store = SessionStore(previewSessions: [], previewLayout: .grid)
        let surface = BrowserSurfaceView(url: URL(string: "https://a.test"), label: "bravo", store: store, cloudPage: page)
        let opened = await page.open()
        XCTAssertFalse(opened)
        XCTAssertFalse(surface.isLive)
        XCTAssertNotNil(page.problem)
    }
}

// MARK: - Stubs

private final class StubHosts: @unchecked Sendable {
    private let lock = NSLock()
    private var hosts: [UUID: StubHost] = [:]
    func host(_ agent: UUID) -> StubHost {
        lock.withLock {
            if let known = hosts[agent] { return known }
            let host = StubHost()
            hosts[agent] = host
            return host
        }
    }
}

private final class StubHost: CloudBrowserHost, @unchecked Sendable {
    var all: [CloudBrowserTab] = []
    var opened = 0, started = 0
    var helper: StubHelper?

    private func make(_ url: String) -> CloudBrowserTab {
        opened += 1
        let tab = CloudBrowserTab(id: UUID(), target: .init(tab: UUID().uuidString, page: UUID().uuidString), url: url)
        all.append(tab)
        return tab
    }

    func tabs() async -> Result<[CloudBrowserTab], MCPToolError> {
        if all.isEmpty { _ = make("about:blank") }
        return .success(all)
    }

    func open(_ url: String) async -> Result<CloudBrowserTab, MCPToolError> { .success(make(url)) }
    func close(_ tab: CloudBrowserTab) async { all.removeAll { $0.id == tab.id } }
    func note(tool: String, on tab: CloudBrowserTab) async {}
    func refused(since: Date) async -> [String] { helper?.navigated == true ? ["Tako: 192.168.1.1:80 was not opened."] : [] }
    func startHelper(_ tabs: [CloudBrowserTab]) async -> Result<any CloudBrowserTooling, MCPToolError> {
        started += 1
        let helper = StubHelper(tabs.map(\.target))
        self.helper = helper
        return .success(helper)
    }
}

/// Numbers its pages in an order of its own, as chrome-devtools-mcp does.
private final class StubHelper: CloudBrowserTooling, @unchecked Sendable {
    private var pages: [DevToolsGate.Tab]
    private var word: String?
    private(set) var marked: DevToolsGate.Tab?
    var dies = false, navigated = false
    private(set) var isRunning = true

    init(_ tabs: [DevToolsGate.Tab]) { pages = tabs.reversed() }

    func call(_ tool: String, _ arguments: [String: Any], seconds: Double) async throws -> [String: Any] {
        if dies { isRunning = false; throw CloudBrowserHelper.Failure.gone }
        if tool == "list_pages" { return CloudBrowserAgent.text("## Pages\n" + pages.indices.map { "\($0 + 7): page" }.joined(separator: "\n")) }
        let page = pages[(arguments["pageId"] as? Int ?? 0) - 7]
        if tool == "evaluate_script", let word, (arguments["function"] as? String)?.contains(word) == true { marked = page }
        guard tool == "navigate_page" else { return CloudBrowserAgent.text("\(tool) on \(page.page)") }
        navigated = true
        return CloudBrowserAgent.text("Successfully navigated.\n## Pages\n7: page (http://192.168.1.1) [selected]")
    }

    func add(_ tab: DevToolsGate.Tab) { pages.append(tab) }
    func remove(_ tab: DevToolsGate.Tab) {}
    func watch(for text: String) { word = text; marked = nil }
    func takeDialogs() -> [String] { navigated ? ["alert \"hi\""] : [] }
    func stop() { isRunning = false }
}

/// As much of Chromium's DevTools as a guard speaks to: a tab and a page at each address asked for.
private final class StubChromium: @unchecked Sendable {
    /// When it tells of its tabs and pages, after it was asked to.
    enum Order {
        case beforeTheAnswer, afterTheAnswer, never
        /// Pages when asked the one time, tabs the next.
        case oneAtATime
        case onceMade(after: TimeInterval)
    }

    private let order: Order, refused: String?, startedAt = Date()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stub-chromium")
    private let lock = NSLock()
    private var connections: [ObjectIdentifier: (connection: NWConnection, page: String?)] = [:]
    private var asked: [String] = []
    /// How often each connection asked for the pages.
    private var rounds: [ObjectIdentifier: Int] = [:]
    /// How often it told of each address, counted once the message was taken, or why it wasn't.
    private var told: [String: Int] = [:]
    /// Sends lines without end, each as soon as the last was taken, to whoever attaches.
    var floods = false
    private var sent = 0
    var flooded: Int { lock.withLock { sent } }
    var openCount: Int { lock.withLock { connections.count } }
    var methods: [String] { lock.withLock { asked } }
    /// For a failure on a machine nobody can look at.
    var summary: String {
        let counts = Dictionary(grouping: methods) { $0 }.map { "\($0.key) \($0.value.count)" }.sorted()
        let looked = [CloudBrowserToolTests.a, CloudBrowserToolTests.b].map { CloudPageGuard.address(nonce: $0) }
        let news = lock.withLock { told }.map { "\($0.key) \($0.value)" }.sorted()
        return "\(openCount) connections, \(String(format: "%.1f", Date().timeIntervalSince(startedAt))) s, asked: \(counts.joined(separator: ", ")); "
            + "looked for: \(looked.joined(separator: ", ")); told: \(news.joined(separator: ", "))"
    }

    init(_ order: Order = .beforeTheAnswer, refusing refused: String? = nil) throws {
        (self.order, self.refused) = (order, refused)
        let parameters = DevToolsSocket.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            let id = ObjectIdentifier(connection)
            lock.withLock { connections[id] = (connection, nil) }
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .failed, .cancelled: lock.withLock { connections[id] = nil }
                default: break
                }
            }
            connection.start(queue: queue)
            receive(connection)
        }
        listener.start(queue: queue)
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        return try XCTUnwrap(URL(string: "ws://127.0.0.1:\(listener.port?.rawValue ?? 0)/"))
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.values.map(\.connection) }.forEach { $0.cancel() }
    }

    func announceWorker(named name: String, on page: String) {
        guard let connection = lock.withLock({ connections.values.first { $0.page == page }?.connection }) else { return XCTFail("nobody is on \(page)") }
        send(["method": "Target.attachedToTarget", "sessionId": "on-" + page,
              "params": ["sessionId": "worker", "targetInfo": ["targetId": "w", "type": "worker", "title": name, "url": "blob:x"]]], connection)
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [self] data, context, _, error in
            let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let frame, frame.opcode != .close else { return connection.cancel() }
            if let data, let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] { answer(message, connection) }
            receive(connection)
        }
    }

    private func answer(_ message: [String: Any], _ connection: NWConnection) {
        let method = message["method"] as? String ?? "", params = message["params"] as? [String: Any] ?? [:]
        lock.withLock { asked.append(method) }
        var result: [String: Any] = [:]
        if method == "Target.setDiscoverTargets", params["discover"] as? Bool == true {
            // Asked too early, Chromium knows the tab without its address, and doesn't tell when it gets one.
            let (times, round) = lock.withLock { () -> (Int, Int) in
                rounds[ObjectIdentifier(connection), default: 0] += 1
                return (asked.filter { $0 == method }.count, rounds[ObjectIdentifier(connection)] ?? 0)
            }
            for (name, nonce) in [("a", CloudBrowserToolTests.a), ("b", CloudBrowserToolTests.b)] {
                for type in ["tab", "page"] {
                    let url = times == 1 && type == "tab" ? "" : "about:blank#tako-" + nonce
                    let news: [String: Any] = ["method": "Target.targetCreated", "params": ["targetInfo": ["targetId": "\(type)-\(name)", "type": type, "url": url]]]
                    switch order {
                    case .beforeTheAnswer: send(news, connection)
                    // Past the next question, too.
                    case .afterTheAnswer: queue.asyncAfter(deadline: .now() + 0.08) { [self] in send(news, connection) }
                    case .oneAtATime: if (type == "tab") == (round % 2 == 0) { send(news, connection) }
                    case .onceMade(let after): if Date().timeIntervalSince(startedAt) > after { send(news, connection) }
                    case .never: break
                    }
                }
            }
        }
        if method == "Target.attachToTarget", let page = params["targetId"] as? String {
            lock.withLock { connections[ObjectIdentifier(connection)]?.page = page }
            result["sessionId"] = "on-" + page
            if floods {
                send(["method": "Target.attachedToTarget", "params": ["sessionId": "on-" + page, "targetInfo": ["targetId": page, "type": "tab"]]], connection)
                flood("on-" + page, connection)
            }
        }
        send(method == refused ? ["id": message["id"] ?? 0, "error": ["code": -32000, "message": "no"]] : ["id": message["id"] ?? 0, "result": result], connection)
    }

    private func flood(_ session: String, _ connection: NWConnection) {
        let line = String(repeating: "x", count: 64 << 10)
        send(["method": "Runtime.consoleAPICalled", "sessionId": session, "params": ["line": line]], connection) { [self] in
            // Enough to tell, on a machine with little memory.
            guard lock.withLock({ sent += line.utf8.count; return sent < 120 << 20 }) else { return }
            flood(session, connection)
        }
    }

    private func send(_ message: [String: Any], _ connection: NWConnection, then: @escaping () -> Void = {}) {
        let data = try? JSONSerialization.data(withJSONObject: message)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        let address = ((message["params"] as? [String: Any])?["targetInfo"] as? [String: Any])?["url"] as? String
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [self] error in
            if let address { lock.withLock { told[error.map { "\(address) (\($0))" } ?? "\"\(address)\"", default: 0] += 1 } }
            if error == nil { then() }
        })
    }
}

private final class Held<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var held: Value?
    var value: Value? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}
