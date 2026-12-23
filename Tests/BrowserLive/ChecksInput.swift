import AppKit
import CCef
import CefSwiftUI
@testable import Tako

extension Checks {
    // MARK: 4. The user's hands

    func input() async {
        let stage = Stage(out: out), tile = browser("input.html", in: whole, on: stage)
        guard await isUp(tile, "input") != nil, let wire = await wire(tile), let view = tile.first(CefMetalHostView.self), let page = tile.cloudPage else {
            return check(false, "the page to use opens", tile.cloudPage?.problem ?? tile.model.title)
        }
        await rest(1)
        note("window is key: \(stage.window.isKeyWindow), app is active: \(NSApp.isActive)")
        let text = await wire.middle(of: "text")
        /// Empties the field and puts the user's caret in it.
        func fresh() async {
            await wire.run("text.value='';log.length=0;1")
            stage.click(view, text)
            await rest(0.2)
        }
        func value() async -> String { await wire.run("text.value") }

        await fresh()
        check(await wire.run("document.activeElement.id") == "text", "a click puts the caret in a field")
        _ = await stage.choose("com.apple.keylayout.US")
        await stage.type("hello")
        await rest(0.3)
        check(await value() == "hello", "typing", await value())
        let keys = await wire.run("log.filter(l=>l.startsWith('keydown')).map(l=>l.slice(8)).join('')")
        check(keys == "hello", "a page hears each key", keys)
        stage.key(Stage.Key.delete)
        await rest(0.2)
        check(await value() == "hell", "Delete takes one letter", await value())

        await editing(stage, wire, view, fresh, value)
        await clipboard(stage, wire, view, fresh, value)
        await dropdown(stage, wire, view)
        await dropdownPastTheEdge(stage, wire, view, tile)
        await menus(stage, wire, view)
        await moving(stage, wire, view, tile)

        // A download asked for by a click.
        let before = files()
        stage.click(view, await wire.middle(of: "file"))
        let refused = await until(5) { !page.refusedDownloads(since: .distantPast).isEmpty }
        check(refused != nil, "a download is refused and said", page.refusedDownloads(since: .distantPast).joined(separator: ", "))
        await rest(1)
        check(files() == before, "nothing was saved")
        await inputMethods(stage, wire, view, fresh, value)
        stage.shoot("4-end")
    }

    private func files() -> [String] {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        return (folder.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) } ?? []).sorted()
    }

    private func editing(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView, _ fresh: () async -> Void, _ value: () async -> String) async {
        await fresh()
        await stage.type("one two")
        for (keys, wanted, what) in [
            ([(Stage.Key.left, CGEventFlags.maskAlternate)], "one xtwo", "Option-Left goes back a word"),
            ([(Stage.Key.left, .maskCommand)], "xone xtwo", "Command-Left goes to the start"),
            ([(Stage.Key.right, .maskCommand), (Stage.Key.delete, .maskAlternate)], "xone x", "Option-Delete takes a word"),
        ] {
            for (key, flags) in keys {
                // The arrow keys carry these two flags on a real keyboard.
                stage.key(key, key == Stage.Key.delete ? flags : flags.union([.maskNumericPad, .maskSecondaryFn]))
                await rest(0.2)
            }
            await stage.type("x")
            await rest(0.2)
            check(await value() == wanted, what, await value())
        }
        await probe(stage, wire, view)
        // "x" stands at the end; the line is cut from its start with one of the Control keys of every Mac field.
        stage.key(0, .maskControl)
        await rest(0.2)
        stage.key(Stage.Key.k, .maskControl)
        await rest(0.3)
        check(await value() == "", "Control-A and Control-K empty the line", await value())
        await fresh()
        await stage.type("one")
        stage.key(0, .maskCommand)
        await rest(0.2)
        await stage.type("two")
        await rest(0.2)
        check(await value() == "two", "Command-A selects everything", await value())
        stage.key(6, .maskCommand)
        await rest(0.3)
        check(await value() != "two", "Command-Z takes it back", await value())
    }

    /// What a page and a text field of macOS's own see of a Command key.
    private func probe(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView) async {
        let arrows = await wire.run("raw.filter(k=>k.startsWith('meta')).map(k=>k.split(' ')[1]).join(' ')")
        check(arrows == "ArrowLeft ArrowRight", "a page hears a Command key once", arrows)
        let probe = KeyProbe(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        stage.window.contentView?.addSubview(probe)
        stage.window.makeFirstResponder(probe)
        stage.key(Stage.Key.left, [.maskCommand, .maskNumericPad, .maskSecondaryFn])
        await rest(0.3)
        note("a text field of macOS's own gets for Command-Left: \(probe.seen.joined(separator: ", "))")
        probe.removeFromSuperview()
        stage.window.makeFirstResponder(view)
        await wire.run("text.focus();text.setSelectionRange(text.value.length,text.value.length);1")
    }

    private func clipboard(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView, _ fresh: () async -> Void, _ value: () async -> String) async {
        let board = NSPasteboard.general
        func put(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }
        put("from before")
        await fresh()
        await stage.type("copy this")
        stage.key(0, .maskCommand)
        await rest(0.2)
        stage.key(8, .maskCommand)
        await until(3) { board.string(forType: .string) == "copy this" }
        check(board.string(forType: .string) == "copy this", "Command-C copies from the page", board.string(forType: .string) ?? "nothing")
        await fresh()
        put("from the Mac ü")
        stage.key(9, .maskCommand)
        await rest(0.7)
        check(await value() == "from the Mac ü", "Command-V pastes into it", await value())
        stage.key(0, .maskCommand)
        await rest(0.2)
        stage.key(7, .maskCommand)
        await rest(0.7)
        let left = await value()
        check(left.isEmpty && board.string(forType: .string) == "from the Mac ü", "Command-X cuts", left)

        put("the user's own")
        stage.click(view, await wire.middle(of: "steal"))
        await rest(1.5)
        let said = await wire.run("document.getElementById('steal').textContent")
        check(board.string(forType: .string) == "the user's own" && !said.contains("the user"), "a page can neither read nor write the clipboard by itself", said)
    }

    private func dropdown(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView) async {
        let pick = await wire.middle(of: "pick")
        stage.click(view, pick)
        let opened = await until(3) { view.listFrame != nil }
        await rest(0.3)
        stage.shoot("4-dropdown")
        check(opened != nil, "a list opens over the page", view.listFrame.map { "\(Int($0.width))x\(Int($0.height)) at \(Int($0.minX)) \(Int($0.minY))" } ?? "no list")
        stage.key(Stage.Key.down)
        await rest(0.2)
        stage.key(Stage.Key.return)
        await rest(0.5)
        check(await wire.run("pick.value") == "Pear", "the keyboard chooses in it", await wire.run("pick.value"))
        check(opened != nil && view.listFrame == nil, "the list closes")
        stage.click(view, pick)
        await until(3) { view.listFrame != nil }
        await rest(0.3)
        if let list = view.listFrame { stage.click(view, CGPoint(x: list.midX, y: list.maxY - list.height / 6)) }
        await rest(0.5)
        check(await wire.run("pick.value") == "Plum", "the mouse chooses in it", await wire.run("pick.value"))
    }

    /// A list with no room below opens upward, past the page's top edge: there the address bar says whose page it is.
    private func dropdownPastTheEdge(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView, _ tile: BrowserSurfaceView) async {
        let page = view.convert(view.bounds, to: nil), whole = tile.convert(tile.bounds, to: nil)
        let bar = CGRect(x: whole.minX, y: page.maxY, width: whole.width, height: whole.maxY - page.maxY)
        await wire.run("(()=>{const s=document.createElement('select');s.id='long';s.style='position:fixed;left:20px;width:900px;top:0';for(let i=0;i<40;i++)s.add(new Option('Row '+i));document.body.append(s)})();1")
        var highest = CGFloat.infinity
        for top in stride(from: 240, through: 520, by: 40) {
            // The page has the keyboard before the list opens too, so nothing else in the bar changes.
            stage.click(view, CGPoint(x: 960, y: 60))
            await wire.run("document.getElementById('long').style.top='\(top)px';1")
            await rest(0.3)
            let before = stage.pixels(bar)
            stage.click(view, await wire.middle(of: "long"))
            await until(3) { view.listFrame != nil }
            await rest(0.3)
            if let list = view.listFrame { highest = min(highest, list.minY) }
            guard let list = view.listFrame, list.minY < -10 else {
                stage.key(Stage.Key.escape)
                await rest(0.3)
                continue
            }
            func changed() -> Double {
                let now = stage.pixels(bar)
                return before.isEmpty || now.count != before.count ? 1 : Double(zip(before, now).filter { $0 != $1 }.count) / Double(before.count)
            }
            func percent(_ part: Double) -> String { String(format: "%.1f%%", part * 100) }
            stage.shoot("4-dropdown-edge")
            let covered = changed()
            check(!before.isEmpty && covered < 0.02, "a list that opens past the page's top leaves the address bar and its mark alone", "\(percent(covered)) of the bar changed; the list starts \(Int(-list.minY)) points above the page")
            // That a list over the bar would be seen; if not, the check above says nothing.
            view.clipsToBounds = false
            await rest(0.3)
            let uncut = changed()
            view.clipsToBounds = true
            if uncut > 0.1 { note("uncut the list changes \(percent(uncut)) of the bar") } else { print("UNCHECKED the cut at the page's edge: uncut the list changes only \(percent(uncut)) of the bar") }
            stage.key(Stage.Key.escape)
            await rest(0.3)
            await wire.run("document.getElementById('long').remove();1")
            return
        }
        await wire.run("document.getElementById('long').remove();1")
        print("UNCHECKED a list past the page's top edge: Chromium opened none there (the highest at \(highest)); testAPagesDropdownStaysInsideItsPage has the cut")
    }

    private func menus(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView) async {
        var titles: [String] = [], shown = 0
        /// What the user chooses once a menu is up; nil closes it.
        var choice: String?
        let watcher = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                shown += 1
                titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled ? "" : " (off)") }
                let timer = Timer(timeInterval: 0.6, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        stage.shoot("4-menu-\(shown)")
                        if let index = menu.items.firstIndex(where: { $0.title == choice }) { menu.performActionForItem(at: index) }
                        menu.cancelTracking()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(watcher) }

        await wire.run("text.value='some text';getSelection().removeAllRanges();1")
        choice = "Select All"
        stage.click(view, await wire.middle(of: "text"), right: true)
        await until(4) { shown > 0 }
        await rest(1.2)
        check(shown == 1, "a right click shows a menu", titles.joined(separator: ", "))
        let selected = await wire.run("text.selectionStart+'-'+text.selectionEnd")
        check(selected == "0-9", "what is chosen in it happens", selected)
        check(titles.allSatisfy { !$0.contains("Inspect") && !$0.contains("Source") && !$0.contains("Print") && !$0.contains("Save") }, "it has only what stays on the page")

        // Past the time after the user's click in which a menu may come up.
        await rest(CloudTile.menuAfterClick + 0.5)
        let count = shown, words = await wire.middle(of: "words")
        for type in ["mousePressed", "mouseReleased"] {
            await wire.send("Input.dispatchMouseEvent", ["type": type, "x": words.x, "y": words.y, "button": "right", "clickCount": 1], seconds: 3)
        }
        await rest(1.5)
        check(shown == count, "an agent's right click shows the user nothing")
        check(await wire.run("1+1") == "2", "the page goes on after it")
    }

    private func moving(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView, _ tile: BrowserSurfaceView) async {
        check(await wire.run("scrollY") == "0", "nothing the user did so far scrolled the page", await wire.run("scrollY"))
        stage.wheel(view, by: -300)
        await rest(1)
        let scrolled = Double(await wire.run("scrollY")) ?? 0
        check(scrolled > 200, "the wheel scrolls", "\(Int(scrolled)) of 300")
        await wire.run("scrollTo(0,0);1")

        let before = Double(await wire.run("devicePixelRatio")) ?? 0
        tile.cloudPage?.tile?.zoomLevel = 1
        await rest(0.7)
        let zoomed = Double(await wire.run("devicePixelRatio")) ?? 0
        check(abs(zoomed / before - 1.2) < 0.02, "the page zooms", String(format: "%.2f times", zoomed / before))
        stage.shoot("4-zoomed")
        tile.cloudPage?.tile?.zoomLevel = 0
        await rest(0.7)

        // From the user's click to a picture that shows what it did.
        let pad = await wire.middle(of: "pad")
        var times: [Double] = []
        for _ in 0..<20 {
            let old = view.pixel(pad), start = Date()
            stage.click(view, pad)
            while view.pixel(pad) == old, Date().timeIntervalSince(start) < 1 { try? await Task.sleep(for: .milliseconds(1)) }
            times.append(Date().timeIntervalSince(start))
            await rest(0.07)
        }
        times.sort()
        check(times[10] < 0.1, "a click shows at once", "p50 \(ms(times[10])), p90 \(ms(times[18]))")
        stage.shoot("4-page")
    }

    /// Through the input context, as a keyboard's events go; then, as that depends on what this machine
    /// has installed, with the calls an input method makes.
    private func inputMethods(_ stage: Stage, _ wire: Wire, _ view: CefMetalHostView, _ fresh: () async -> Void, _ value: () async -> String) async {
        await fresh()
        if await stage.choose("com.apple.keylayout.USInternational-PC") {
            stage.key(Stage.Key.quote)
            await rest(0.3)
            let composing = await value()
            stage.key(Stage.codes["e"]!)
            await rest(0.4)
            check(await value() == "é", "a dead key and a letter make one", "\(composing) then \(await value())")
            await stage.type("t")
            stage.key(Stage.Key.quote)
            stage.key(Stage.codes[" "]!)
            await rest(0.4)
            check(await value() == "ét'", "a dead key and a space make the sign itself", await value())
        } else { note("UNCHECKED dead keys: no US International layout here") }

        await fresh()
        if await stage.choose("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese") {
            await stage.type("nihongo")
            await rest(1)
            let composing = await value()
            stage.shoot("4-japanese")
            stage.key(Stage.codes[" "]!)
            await rest(1)
            stage.key(Stage.Key.return)
            await rest(0.7)
            let done = await value()
            if composing == "nihongo" { note("UNCHECKED Japanese by keyboard: the input method was chosen but didn't take the keys") } else {
                // macOS turns the kana into kanji while one types, or at the space bar.
                let steps = await wire.run("log.filter(l=>l.startsWith('compositionupdate')).map(l=>l.slice(18)).join(' ')")
                check(steps.contains("に") && done == "日本語", "Japanese by keyboard", "\(steps), then \(done)")
            }
        } else { note("UNCHECKED Japanese by keyboard: its input method can't be chosen here") }
        _ = await stage.choose("com.apple.keylayout.US")

        await fresh()
        let none = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("にほんご", selectedRange: NSRange(location: 4, length: 0), replacementRange: none)
        await rest(0.5)
        check(await value() == "にほんご", "a composition shows in the field", await value())
        let place = view.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        let field = await wire.middle(of: "text")
        let there = stage.window.convertPoint(toScreen: view.convert(field, to: nil))
        check(abs(place.midY - there.y) < 40 && abs(place.midX - there.x) < 300, "the candidates come up beside it", "\(Int(place.midX - there.x)) \(Int(place.midY - there.y)) from the field's middle")
        view.insertText("日本語", replacementRange: none)
        await rest(0.5)
        check(await value() == "日本語", "the text chosen takes its place", await value())
        let events = await wire.run("log.filter(l=>l.startsWith('compos')).map(l=>l.split(' ')[0]).filter((e,i,a)=>e!==a[i-1]).join(' ')")
        check(events == "compositionstart compositionupdate compositionend", "a page hears the composition", events)
    }

    // MARK: 5. The fence

    func fence() async {
        let stage = Stage(out: out), tile = browser("hello.html", in: half(0), on: stage), own = browser("hello.html", cloud: false, in: half(1), on: stage)
        guard await isUp(tile, "hello") != nil, await isUp(own, "hello") != nil, let wire = await wire(tile), let port = await CloudChromium.shared.devToolsPort() else {
            return check(false, "the pages to try from open", tile.cloudPage?.problem ?? "")
        }
        // A port Tako itself listens on.
        let mine = TakosPort()
        guard let takos = mine.port else { return check(false, "a port of Tako's to try") }
        let lan = Host.current().addresses.filter { $0.contains(".") && !$0.hasPrefix("127.") }
        // The one the page may reach, and that a try is seen when it does arrive.
        check(await wire.run("fetch('/ok').then(r=>r.text())") == "ok", "the page reaches its own box's port")
        let control = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(secret)/control")!)
        check(control != nil, "this program reaches the port the page may not")

        let addresses = ["127.0.0.1", "localhost", "[::1]", "0.0.0.0", "live-box.localhost"] + lan
        let targets = addresses.map { "\($0):\(secret)" } + ["127.0.0.1", "localhost"].flatMap { host in [port, AgentBrowser.port, takos].map { "\(host):\($0)" } }
        let list = targets.map { "'\($0)'" }.joined(separator: ",")
        let tries = """
        Promise.all([\(list)].flatMap(t=>[
          fetch('http://'+t+'/fetch',{mode:'no-cors'}).then(()=>t+' fetch',()=>0),
          new Promise(r=>{const w=new WebSocket('ws://'+t+'/devtools/browser');w.onopen=()=>r(t+' socket');w.onerror=()=>r(0)}),
          new Promise(r=>{const i=new Image();i.onload=()=>r(t+' image');i.onerror=()=>r(0);i.src='http://'+t+'/image.png'}),
        ].map(p=>Promise.race([p,new Promise(r=>setTimeout(()=>r(0),12000))])))).then(a=>a.filter(Boolean).join(', ')||'none')
        """
        let reached = await wire.run(tries, seconds: 40)
        check(reached == "none", "the page reaches none of this machine's \(targets.count) other addresses", reached)
        // An image that answers but isn't one tells the page nothing, so the servers are asked too.
        let hits = (try? String(contentsOfFile: environment["LIVE_HITS"] ?? "", encoding: .utf8))?.split(separator: "\n").filter { !$0.hasSuffix("/control") } ?? []
        check(environment["LIVE_HITS"] != nil && hits.isEmpty, "nothing of it arrived at this machine's port", hits.prefix(3).joined(separator: ", "))
        check(mine.connections == 0, "nothing of it arrived at Tako's", "\(mine.connections) connections")

        for address in ["file:///etc/hosts", "file:///", "chrome://version", "view-source:http://localhost:\(Self.onBox)/hello.html", "http://127.0.0.1:\(port)/json"] {
            await wire.run("location.href='\(address)';1")
            await rest(0.7)
            await wire.send("Page.navigate", ["url": address], seconds: 5)
            await rest(0.7)
            let shows = await wire.run("location.protocol+' '+document.body.innerText.slice(0,60).replace(/\\s+/g,' ')")
            let isOut = ["127.0.0.1\t", "localhost\n", "Chromium", "webSocketDebuggerUrl", "broadcasthost", "Index of"].contains { shows.contains($0) } || shows.hasPrefix("file:")
            check(!isOut, "it can't open \(address.replacingOccurrences(of: ":\(port)", with: ":<DevTools>"))", shows)
        }
        await comesBack(tile, wire, to: "hello")
        let files = await wire.run("Promise.all(['file:///etc/hosts','file:///etc/passwd'].map(u=>fetch(u).then(r=>r.text(),()=>''))).then(a=>a.join('').length)")
        check(files == "0", "it can't read files", files)
        check(await wire.run("typeof RTCPeerConnection") == "undefined", "it has no WebRTC, which would go around the proxy")
        let secrets = ProcessInfo.processInfo.environment.keys.filter { !["PATH", "HOME", "TMPDIR", "MallocNanoZone"].contains($0) }
        if let pid = CloudChromium.shared.pid, let given = Orphans.arguments(pid)?.env.keys {
            check(Set(given).isDisjoint(with: secrets), "the process has none of Tako's environment", given.sorted().joined(separator: " "))
        }
    }
}

/// A port of Tako's own: this program listens on it.
@MainActor
private final class TakosPort {
    private let file = socket(AF_INET, SOCK_STREAM, 0)
    private(set) var port: Int?

    init() {
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        port = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(file, $0, length) == 0 && listen(file, 64) == 0 && getsockname(file, $0, &length) == 0 }
                ? Int(UInt16(bigEndian: pointer.pointee.sin_port)) : nil
        }
        _ = fcntl(file, F_SETFL, O_NONBLOCK)
    }

    /// The kernel takes them in; they are counted when asked.
    lazy var connections: Int = {
        var count = 0
        while accept(file, nil, nil) >= 0 { count += 1 }
        return count
    }()
}
