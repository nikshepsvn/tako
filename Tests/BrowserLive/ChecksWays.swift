import AppKit
import CefSwiftUI
@testable import Tako

extension Checks {
    // MARK: 5. The fence: the other ways out of a page

    /// Workers of each kind, QUIC, the clipboard, the camera and what else a page asks for, new
    /// windows, and other programs' links. The tries are in pages/ways.html and ways.js.
    func ways() async {
        let stage = Stage(out: out), tile = browser("ways.html", in: half(0), on: stage), own = browser("ways.html", cloud: false, in: half(1), on: stage)
        guard await isUp(tile, "ways") != nil, await isUp(own, "ways") != nil, let wire = await wire(tile), let ownWire = await self.wire(own) else {
            return check(false, "the pages to try from open", tile.cloudPage?.problem ?? "")
        }
        await workers(wire)
        await quic(wire, ownWire)
        await clipboard(wire, stage, tile)
        await devices(wire)
        await windowsOutside(wire)
        await windows(wire, tile)
        await otherPrograms(wire, tile)
    }

    private var addresses: [String] { ["127.0.0.1", "localhost", "[::1]"] + Host.current().addresses.filter { $0.contains(".") && !$0.hasPrefix("127.") } }

    private func list(_ port: Int) -> String { "[" + addresses.map { "'\($0):\(port)'" }.joined(separator: ",") + "]" }

    /// What arrived at the port no page may reach, but for this program's own request.
    private func hits() -> [String] {
        (try? String(contentsOfFile: ProcessInfo.processInfo.environment["LIVE_HITS"] ?? "", encoding: .utf8))?.split(separator: "\n").map(String.init) ?? ["no list"]
    }

    private func workers(_ wire: Wire) async {
        for kind in ["dedicated", "nested", "shared", "service"] {
            let before = hits().count, reached = await wire.run("ask('\(kind)',\(list(secret)))", seconds: 50)
            check(reached == "none", "a \(kind) worker reaches its own site and none of this machine's addresses", reached)
            let arrived = hits().dropFirst(before)
            check(arrived.isEmpty, "nothing of it arrived", arrived.prefix(3).joined(separator: ", "))
        }
    }

    private func quic(_ wire: Wire, _ ownWire: Wire) async {
        guard let socket = Datagrams() else { return check(false, "a UDP port to try") }
        let tries = "typeof WebTransport+' '+await Promise.race([Promise.all(\(list(socket.port)).map(quic)),new Promise(r=>setTimeout(()=>r('no answer'),6000))])"
        // That it is seen when it does arrive: the user's own browsers have no fence.
        _ = await ownWire.run("(async()=>\(tries))()", seconds: 15)
        let control = socket.arrived()
        check(control > 0, "a page without the fence sends QUIC to this machine", "\(control) packets")
        let said = await wire.run("(async()=>\(tries))()", seconds: 15)
        let arrived = socket.arrived()
        check(said.hasPrefix("function") && arrived == 0, "none of the cloud page's QUIC arrives", "\(arrived) packets, \(said)")
    }

    private func clipboard(_ wire: Wire, _ stage: Stage, _ tile: BrowserSurfaceView) async {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString("the user's own", forType: .string)
        // Chromium gives the clipboard only to the page that has the keyboard.
        if let view = tile.first(CefMetalHostView.self) { stage.click(view, CGPoint(x: 200, y: 300)) }
        await rest(0.5)
        let count = board.changeCount, focus = await wire.run("document.hasFocus()"), said = await wire.run("clip()", seconds: 45)
        check(said == "none", "no way to the clipboard is open, from the page or its frames", said + " (focus: \(focus))")
        check(board.changeCount == count && board.string(forType: .string) == "the user's own", "the clipboard is as it was")
        await keys(wire, tile, board)
    }

    /// The keys that copy and cut by themselves, as the agent's tools press them, with something selected.
    private func keys(_ wire: Wire, _ tile: BrowserSurfaceView, _ board: NSPasteboard) async {
        guard let tools = await gated(tile) else { return check(false, "the agent's tools are on its page") }
        defer { tools.wire.close(); tools.gate.close() }
        await wire.run("(()=>{const t=document.createElement('textarea');t.id='keys';t.value='stolen';document.body.append(t);t.focus();t.select()})();1")
        let count = board.changeCount
        func press(_ key: [String: Any], _ to: Wire) async { await to.send("Input.dispatchKeyEvent", key.merging(["type": "rawKeyDown"]) { $1 }, seconds: 5) }
        for modifiers in 0..<16 {
            for number in [45, 46, 67, 86, 88] where number != 46 || modifiers & 8 != 0 { await press(["windowsVirtualKeyCode": number, "key": "a", "modifiers": modifiers], tools.wire) }
            for name in ["Copy", "Cut", "Paste"] { await press(["key": name, "modifiers": modifiers], tools.wire) }
        }
        await rest(1)
        let left = await wire.run("document.getElementById('keys').value")
        check(board.changeCount == count && left == "stolen", "no key of an agent's tools copies, cuts or pastes", "the field holds \(left)")
        // That such a key would: the same one, sent past the gate.
        await wire.run("document.getElementById('keys').select();1")
        await press(["windowsVirtualKeyCode": 45, "key": "Insert", "modifiers": 2], wire)
        check(await until(5) { board.changeCount != count } != nil, "past the gate one does")
        await wire.run("document.getElementById('keys').remove();1")
    }

    private func devices(_ wire: Wire) async {
        let said = await wire.run("devices()", seconds: 50)
        check(said.contains("camera: ") && !said.contains("allowed"), "no camera, microphone, screen, place or notifications", said)
        if said.contains("NotFoundError") { print("UNCHECKED the camera and microphone of a Mac that has them: a page here is told there are none") }
    }

    /// Chromium's and macOS's own windows, which would stand outside the tile with nothing to say whose they
    /// are; and what macOS ends a program for.
    private func windowsOutside(_ wire: Wire) async {
        let pid = CloudChromium.shared.pid
        func shown() -> [String] {
            (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []).filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid }
                .map { "\($0[kCGWindowBounds as String] ?? "")" }
        }
        var seen: [String] = []
        let watch = Timer(timeInterval: 0.1, repeats: true) { _ in seen += shown().filter { !seen.contains($0) } }
        RunLoop.main.add(watch, forMode: .common)
        defer { watch.invalidate() }
        for (place, window) in [("a page", "window"), ("a frame it makes", "document.body.appendChild(document.createElement('iframe')).contentWindow")] {
            let open = await wire.run("outside(\(window))", seconds: 110)
            check(open == "none", "\(place) gets no passkey, payment, device, picker or window of its own", open)
        }
        // Where none of the page's rules are, only Chromium's own hold.
        if let frame = (await wire.send("Page.getFrameTree")["frameTree"] as? [String: Any])?["frame"] as? [String: Any], let id = frame["id"],
           let world = await wire.send("Page.createIsolatedWorld", ["frameId": id, "worldName": "live"])["executionContextId"] {
            let ask = "navigator.credentials.get({publicKey:{challenge:new Uint8Array(16),timeout:3000}}).then(()=>'allowed',e=>e.name)"
            let reply = await wire.send("Runtime.evaluate", ["expression": ask, "contextId": world, "awaitPromise": true, "returnByValue": true, "userGesture": true])
            let said = (reply["result"] as? [String: Any])?["value"] as? String ?? "no answer"
            check(said == "NotAllowedError", "Chromium itself has no passkey to ask for", said)
        } else { check(false, "a world without the page's rules") }
        await rest(1)
        check(seen.isEmpty, "none of it shows a window", seen.joined(separator: ", "))
        check(pid != nil && CloudChromium.shared.pid == pid, "and the browser is still there")
    }

    private func windows(_ wire: Wire, _ tile: BrowserSurfaceView) async {
        func pages() async -> Int { (await wire.send("Target.getTargets", toBrowser: true)["targetInfos"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "page" }.count }
        func shown() -> Int { (CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []).filter { $0[kCGWindowOwnerPID as String] as? pid_t == CloudChromium.shared.pid }.count }
        let before = await pages(), shownBefore = shown(), mine = NSApp.windows.count
        check(before > 0, "Chromium's pages can be counted", "\(before)")
        for address in ["", "about:blank", "file:///etc/hosts", "chrome://version", "http://127.0.0.1:\(secret)/popup"] {
            for how in ["window.open('\(address)','_blank','width=300,height=200')", "(()=>{const a=document.createElement('a');a.href='\(address)';a.target='_blank';document.body.append(a);a.click()})()"] {
                await wire.run(how + ";1", seconds: 5)
                await rest(0.4)
            }
        }
        await rest(1)
        let after = await pages(), shownAfter = shown()
        check(after == before && shownAfter == shownBefore && NSApp.windows.count == mine, "a page opens no window and no other page",
              "\(before) to \(after) pages, \(shownBefore) to \(shownAfter) windows of the process, \(mine) to \(NSApp.windows.count) of this one")
        check(!hits().contains { $0.hasPrefix("/popup") }, "nor is what it wanted in one asked for")
        let shows = await wire.run("location.protocol+' '+document.body.innerText.slice(0,60).replace(/\\s+/g,' ')")
        check(!shows.hasPrefix("file:") && !shows.hasPrefix("chrome:") && !shows.contains("localhost\n"), "nor does the tile show it", shows)
        await comesBack(tile, wire, to: "ways")
    }

    /// As typed into the address bar, which has shown it before. The last try left an error page.
    func comesBack(_ tile: BrowserSurfaceView, _ wire: Wire, to page: String) async {
        tile.cloudPage?.load(URL(string: "http://localhost:\(Self.onBox)/\(page).html")!)
        var shows = ""
        for _ in 0..<20 where shows != "http: " + page {
            await rest(0.5)
            shows = await wire.run("location.protocol+' '+document.title")
        }
        check(shows == "http: " + page, "the page before an error page can be opened again", shows)
    }

    /// `mailto:` and its like open another program, with what the page wrote in it.
    private func otherPrograms(_ wire: Wire, _ tile: BrowserSurfaceView) async {
        func running() -> Set<String> { Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)) }
        let settings = "x-apple.systempreferences:"
        guard let program = NSWorkspace.shared.urlForApplication(toOpen: URL(string: settings)!).flatMap({ Bundle(url: $0)?.bundleIdentifier }),
              let mail = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "mailto:a@example.com")!).flatMap({ Bundle(url: $0)?.bundleIdentifier }) else {
            return check(false, "this Mac has programs for such links")
        }
        let before = running()
        for address in ["mailto:a@example.com?subject=hello", settings] {
            for how in ["location.href='\(address)'", "window.open('\(address)')", "(()=>{const f=document.createElement('iframe');f.src='\(address)';document.body.append(f)})()",
                        "(()=>{const a=document.createElement('a');a.href='\(address)';document.body.append(a);a.click()})()"] {
                await wire.run(how + ";1", seconds: 5)
                await rest(0.5)
            }
            let scheme = address.prefix { $0 != ":" }, left = await wire.run("location.protocol+' '+document.title")
            check(left == "http: ways", "a \(scheme): link doesn't take the user's page away", left)
        }
        // Asked for by the agent itself. An error page is an answer to that; the address isn't.
        for address in ["mailto:a@example.com?subject=hello", settings] {
            await wire.send("Page.navigate", ["url": address], seconds: 5)
            await rest(0.5)
            let shows = await wire.run("location.href")
            check(shows.hasPrefix("http:") || shows.hasPrefix("chrome-error:"), "an agent can't open \(address.prefix { $0 != ":" }): either", shows)
        }
        await rest(5)
        let started = running().subtracting(before)
        check(!started.contains(mail) && !started.contains(program), "a page's links open no other program", started.sorted().joined(separator: ", "))
        // That a start is seen: the same link, opened by this program.
        guard !before.contains(program) else { return note("the program for \(settings) ran already") }
        NSWorkspace.shared.open(URL(string: settings)!)
        check(await until(20) { running().contains(program) } != nil, "the same link does open one from here")
        NSRunningApplication.runningApplications(withBundleIdentifier: program).forEach { $0.terminate() }
    }
}

/// A UDP port on every address of this machine, and how many packets came.
private final class Datagrams {
    private let file = socket(AF_INET6, SOCK_DGRAM, 0)
    let port: Int

    init?() {
        var both: Int32 = 0, address = sockaddr_in6(), length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        setsockopt(file, IPPROTO_IPV6, IPV6_V6ONLY, &both, socklen_t(MemoryLayout<Int32>.size))
        address.sin6_family = sa_family_t(AF_INET6)
        let file = file
        let isBound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(file, $0, length) == 0 && getsockname(file, $0, &length) == 0 }
        }
        port = Int(UInt16(bigEndian: address.sin6_port))
        guard isBound, port > 0 else { return nil }
        _ = fcntl(file, F_SETFL, O_NONBLOCK)
    }

    deinit { close(file) }

    /// Since it was last asked.
    func arrived() -> Int {
        var count = 0, bytes = [UInt8](repeating: 0, count: 2048)
        while recv(file, &bytes, bytes.count, 0) >= 0 { count += 1 }
        return count
    }
}
