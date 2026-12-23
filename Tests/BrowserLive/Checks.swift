import AppKit
import CefSwiftUI
@testable import Tako

@MainActor
final class Checks {
    /// The port the pages are served on, and one of this machine's no page may reach.
    let site: Int, secret: Int
    let out: URL
    let store = SessionStore(previewSessions: [])
    /// The port the site has on the agents' box, as far as their pages know.
    static let onBox = 3000
    private let started = Date()

    init(site: Int, secret: Int, out: URL) {
        (self.site, self.secret, self.out) = (site, secret, out)
        CloudBrowsers.shared.stubBox = "live"
        ForwardedPorts.set([site: .init(remote: Self.onBox, host: "live-box.localhost")], box: "live")
    }

    func run(_ arguments: [String]) async {
        switch arguments.first {
        case "page": await page()
        case "keep": await keep()
        case "death": await death()
        case "cost": await cost(arguments.dropFirst().first ?? "none", arguments.dropFirst(2).first ?? "still")
        case "input": await input()
        case "fence": await fence()
        case "ways": await ways()
        case "stay": await stay(quits: arguments.last == "quit")
        default: print("FAIL unknown check")
        }
    }

    // MARK: Saying

    func check(_ passed: Bool, _ what: String, _ seen: String = "") { print("\(passed ? "PASS" : "FAIL") \(what)" + (seen.isEmpty ? "" : ": \(seen)")) }
    func note(_ text: String) { print("NOTE \(text)") }
    func ms(_ seconds: Double?) -> String { seconds.map { String(format: "%.0f ms", $0 * 1000) } ?? "never" }

    // MARK: Tiles

    /// A browser as a cloud agent's is made (TerminalSession.makeSurface), or as the user's own.
    func browser(_ page: String, cloud: Bool = true, in frame: CGRect, on stage: Stage) -> BrowserSurfaceView {
        let url = URL(string: cloud ? "http://localhost:\(Self.onBox)/\(page)" : "http://127.0.0.1:\(site)/\(page)")
        let view = BrowserSurfaceView(url: url, label: cloud ? "cloud" : "own", store: store,
                                      cloudPage: cloud ? CloudBrowserPage(session: UUID(), owner: UUID(), url: url) : nil)
        view.frame = frame
        stage.window.contentView?.addSubview(view)
        return view
    }

    func isUp(_ browser: BrowserSurfaceView, _ title: String, within limit: Double = 40) async -> Double? {
        await until(limit) { browser.model.title == title || browser.cloudPage?.problem != nil && browser.cloudPage?.tile == nil }.flatMap { browser.model.title == title ? $0 : nil }
    }

    func wire(_ browser: BrowserSurfaceView) async -> Wire? {
        if let page = browser.cloudPage {
            guard let port = await CloudChromium.shared.devToolsPort(), let tab = page.tab else { return nil }
            return await Wire(port: port) { $0["targetId"] as? String == tab.page }
        }
        return await Wire(port: AgentBrowser.port) { ($0["url"] as? String)?.hasPrefix("http://127.0.0.1") == true }
    }

    /// What Chromium says it shows, for a page that isn't found.
    private func addresses() async -> String {
        guard let port = await CloudChromium.shared.devToolsPort(), let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return "no DevTools port" }
        guard let (data, _) = try? await URLSession.shared.data(from: url), let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return "no answer" }
        return list.isEmpty ? "none" : list.map { "\($0["type"] ?? "?") \($0["url"] ?? "?")" }.joined(separator: ", ")
    }

    /// The page as its agent's tools reach it.
    func gated(_ browser: BrowserSurfaceView) async -> (gate: DevToolsGateServer, wire: Wire)? {
        guard let port = await CloudChromium.shared.devToolsPort(), let tab = browser.cloudPage?.tab,
              let address = await DevToolsSocket.browserAddress(port: port) else { return nil }
        let gate = DevToolsGateServer(tabs: [tab], browser: address)
        return await Wire(port: port, gate: gate) { $0["targetId"] as? String == tab.page }.map { (gate, $0) }
    }

    func half(_ index: Int) -> CGRect { CGRect(x: CGFloat(index) * 500, y: 0, width: 500, height: Stage.size.height) }
    let whole = CGRect(origin: .zero, size: Stage.size)

    /// Whether the tile shows hello.html: one green from edge to edge below its words.
    func isGreen(_ view: CefMetalHostView) -> Bool {
        view.pixel(CGPoint(x: view.bounds.midX, y: view.bounds.height * 0.8)).map { abs(Int($0 >> 16)) < 40 && abs(Int($0 >> 8 & 255) - 0xaa) < 40 && abs(Int($0 & 255) - 0x55) < 40 } ?? false
    }

    // MARK: 1. A page in a tile

    func page() async {
        let stage = Stage(out: out), tile = browser("hello.html", in: whole, on: stage)
        note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString); a URL writes about:blank#tako-a as \(URL(string: "about:blank#tako-a")?.absoluteString ?? "nothing")")
        let took = await isUp(tile, "hello")
        await rest(1)
        stage.shoot("1-page")
        if took == nil { note("Chromium's pages: " + (await addresses())) }
        check(took != nil, "a cloud page shows in a tile", took.map { ms($0) + " from nothing" } ?? "title \(tile.model.title), problem \(tile.cloudPage?.problem ?? "none")")
        guard took != nil, let pid = CloudChromium.shared.pid else { return }
        check(ProcessUsage.path(pid)?.hasSuffix("Tako.app/Contents/Frameworks/Tako Browser.app/Contents/MacOS/Tako Browser") == true, "it is painted by the Tako Browser.app inside Tako.app")
        check(!AgentBrowser.shared.isRunning, "Tako's own Chromium didn't start for it")
        guard let view = tile.first(CefMetalHostView.self) else { return check(false, "the tile has its view") }
        check(isGreen(view), "the picture in the tile is the page's", view.pixel(CGPoint(x: 500, y: 480)).map { String($0, radix: 16) } ?? "no picture")
        let wire = await wire(tile)
        check(wire != nil, "an agent's tools reach the page")
        let size = await wire?.run("innerWidth+' '+innerHeight") ?? ""
        check(size == "1000 598", "the page has the tile's size", size)
        tile.frame = half(0)
        let second = Date(), another = browser("input.html", in: half(1), on: stage)
        check(await isUp(another, "input") != nil, "a second one opens beside it", ms(Date().timeIntervalSince(second)))
        await rest(1)
        stage.shoot("1-two")
        // The blue box of input.html.
        let box = await self.wire(another)?.middle(of: "pad") ?? .zero
        let other = another.first(CefMetalHostView.self)?.pixel(box)
        check(isGreen(view) && other.map { $0 & 255 > 200 && $0 >> 16 < 80 } == true, "both show their own page at once", other.map { String($0, radix: 16) } ?? "no picture")
        stage.window.setContentSize(CGSize(width: 800, height: 600))
        tile.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        await rest(1)
        let resized = await wire?.run("innerWidth+' '+innerHeight") ?? ""
        check(resized == "400 558", "the page follows its tile's size", resized)
        let picture = view.pictureSize ?? .zero, scale = stage.window.backingScaleFactor
        check(picture == CGSize(width: 400 * scale, height: 558 * scale) && isGreen(view), "and so does its picture", "\(Int(picture.width))x\(Int(picture.height))")
        stage.shoot("1-resized")
        await marks(stage)
    }

    /// The tile's header says whose browser it is at any width; the address bar does in every picture.
    private func marks(_ stage: Stage) async {
        TerminalSessionFactory.store = store
        var spec = LaunchSpec(label: "docs-site", kind: .browser, cwd: "/")
        spec.fenced = true
        let session = TerminalSession(spec: spec, resume: false), model = TileHeaderModel(session: session), nothing: () -> Void = {}
        model.setVisible(true, session: session)
        let actions = TileActions(select: nothing, zoom: nothing, minimize: nothing, detach: nothing, close: nothing, wake: nothing, drag: { _ in }, dragEnded: nothing)
        for (index, width) in [420.0, 200].enumerated() {
            let header = TileHeaderHost(rootView: TileHeader(model: model, actions: actions))
            header.frame = CGRect(x: 0, y: 40 * index, width: Int(width), height: 32)
            stage.window.contentView?.addSubview(header)
        }
        await rest(1)
        stage.shoot("1-marks")
        check(model.snapshot.cloudMark != nil, "a cloud browser's tile says so", model.snapshot.cloudMark ?? "nothing")
    }

    // MARK: 1. Sign-ins

    /// What was signed in to outlives its page, and goes when its box's agents have.
    func keep() async {
        let stage = Stage(out: out), tile = browser("video.html", in: whole, on: stage)
        guard await isUp(tile, "ready") != nil, let page = tile.cloudPage, let first = await wire(tile), let pid = CloudChromium.shared.pid else {
            return check(false, "sign-ins: a page opens", tile.cloudPage?.problem ?? tile.model.title)
        }
        await first.run("document.cookie='in=yes';1")
        check(await first.run("document.cookie") == "in=yes", "sign-ins: a page has one, for as long as the browser runs")
        tile.goDormant()
        await rest(CloudChromium.shared.lingers + 5)
        check(page.tile == nil && CloudChromium.shared.pid == pid, "sign-ins: the page is closed and the browser stays")
        let before = Load.now()
        await rest(12)
        let load = Load.now(), size = load.memory.filter { $0.key != getpid() }.values.reduce(0, +) / 1_048_576
        check(size < 150, "sign-ins: keeping them costs less than 150 MB", "\(size) MB, \(load.since(before))")
        tile.goLive()
        check(await cookie(of: tile) == "in=yes" && CloudChromium.shared.pid == pid, "sign-ins: the page comes back signed in")
        // As CloudBrowsers.endSignIns does.
        page.signInsEnded()
        CloudChromium.shared.keep(only: [])
        check(page.tile == nil && page.problem == CloudBrowserPage.signInsEnded, "sign-ins ended: the tile says so", page.problem ?? "nothing")
        stage.shoot("1-ended")
        let gone = await until(CloudChromium.shared.lingers + 5) { !ProcessUsage.children(of: getpid()).contains(pid) }
        check(gone != nil, "sign-ins ended: the browser goes", String(format: "%.0f s", gone ?? -1))
        page.reload()
        let left = await cookie(of: tile)
        check(left == "", "sign-ins ended: Reload opens the page without them", left ?? "it didn't open")
        await full(tile)
    }

    /// A page that fills its caches, which are in the browser's memory. What that holds is counted four
    /// times, so that a quarter of the limit is enough and a runner has room for it.
    private func full(_ tile: BrowserSurfaceView) async {
        guard let page = tile.cloudPage, let wire = await wire(tile), let pid = CloudChromium.shared.pid else { return check(false, "full: a page is open") }
        func size() -> UInt64 { (ProcessUsage.read(pid)?.footprint ?? 0) >> 20 }
        let real = CloudChromium.shared.measure, before = size()
        CloudChromium.shared.measure = { real($0) * 4 }
        defer { CloudChromium.shared.measure = real }
        guard before < 150 else { return check(false, "full: it is small before", "\(before) MB") }
        await wire.run("document.cookie='full=yes';1")
        async let filling = wire.run("""
        (async()=>{const c=await caches.open('full'),b=new Uint8Array(20<<20);let n=0;
        try{for(;n<40;n++){for(let i=0;i<b.length;i+=65536)crypto.getRandomValues(b.subarray(i,i+65536));await c.put('/full'+n,new Response(b.slice()))}}catch(e){return n+' '+e.name}return n+''})()
        """, seconds: 20)
        let ended = await until(20) { page.problem != nil }
        check(ended != nil && page.problem?.contains("which stored the most") == true, "full: its box's pages are closed and the tile says why", "\(ms(ended)), \(page.problem ?? "nothing")")
        _ = await filling
        check(page.takeUntold() == page.problem, "full: its agent will hear it with the next answer")
        let back = await until(5) { size() < before + 60 }
        check(back != nil && CloudChromium.shared.pid == pid, "full: the memory comes back and the browser stays, for the other boxes", "\(before) MB before, \(size()) MB now, \(ms(back))")
        page.reload()
        let left = await cookie(of: tile)
        check(left == "" && CloudChromium.shared.pid == pid, "full: Reload opens the page again, signed out", left ?? "it didn't open")
    }

    /// Once its page is there; nil when it doesn't come.
    private func cookie(of tile: BrowserSurfaceView) async -> String? {
        guard await until(30, { tile.cloudPage?.tab != nil }) != nil, let wire = await wire(tile) else { return nil }
        for _ in 0..<100 {
            if await wire.run("location.pathname+document.readyState") == "/video.htmlcomplete" { return await wire.run("document.cookie") }
            await rest(0.1)
        }
        return nil
    }

    // MARK: 2. Killed, stuck, flooded

    func death() async {
        let stage = Stage(out: out), first = browser("hello.html", in: half(0), on: stage), second = browser("input.html", in: half(1), on: stage)
        // One of the user's own, in Tako's own Chromium, which must not notice any of this.
        let ownStage = Stage(out: out, size: CGSize(width: 500, height: 400)), own = browser("hello.html", cloud: false, in: CGRect(x: 0, y: 0, width: 500, height: 400), on: ownStage)
        stage.window.makeKeyAndOrderFront(nil)
        let isReady = [await isUp(first, "hello"), await isUp(second, "input"), await isUp(own, "hello")].allSatisfy { $0 != nil }
        check(isReady, "two cloud pages and one of the user's own are open")
        guard isReady, let ownWire = await wire(own), let pid = CloudChromium.shared.pid else { return }

        let hold = Hold()
        kill(pid, SIGKILL)
        let told = await until(5) { first.cloudPage?.problem != nil && second.cloudPage?.problem != nil }
        check(told != nil, "killed: both tiles say so", "\(ms(told)), \(first.cloudPage?.problem ?? "nothing")")
        await rest(0.5)
        let held = hold.end()
        check(held < 0.3, "killed: Tako's main thread goes on", "held up for \(ms(held)) at most")
        stage.shoot("2-killed")
        check(await ownWire.run("1+1") == "2", "killed: the user's own page goes on")
        first.isHidden = true
        first.isHidden = false
        await rest(1)
        check(first.cloudPage?.tile == nil, "killed: showing the tile again doesn't open it")
        first.cloudPage?.reload()
        check(await until(20) { first.cloudPage?.tab != nil && CloudChromium.shared.pid != pid } != nil, "killed: Reload brings it back", first.cloudPage?.problem ?? "")

        guard let next = CloudChromium.shared.pid, next != pid else { return check(false, "stuck: there is a process to stop") }
        await rest(2)
        kill(next, SIGSTOP)
        let ended = await until(40) { first.cloudPage?.problem != nil }
        check(ended != nil, "stuck: it is ended", String(format: "%.0f s, ", ended ?? -1) + (first.cloudPage?.problem ?? "nothing"))
        check(await until(3) { ProcessUsage.children(of: getpid()).contains(next) == false } != nil, "stuck: the process is gone")
        check(await ownWire.run("1+1") == "2", "stuck: the user's own page goes on")

        await floodTheGate(first, second)
        for flood in ["console", "title", "frames"] { await floodIt(flood, first, second, stage, ownWire) }
    }

    /// A page logs as much as Chromium can still pass on, and its agent's tools have stopped reading.
    private func floodTheGate(_ first: BrowserSurfaceView, _ second: BrowserSurfaceView) async {
        for tile in [first, second] where tile.cloudPage?.tab == nil { tile.cloudPage?.reload() }
        guard await until(30, { first.cloudPage?.tab != nil && second.cloudPage?.tab != nil }) != nil,
              let stuck = await gated(first), let other = await gated(second) else { return check(false, "flood of the gate: two agents' tools are on their pages") }
        await stuck.wire.send("Runtime.enable")
        stuck.wire.isDeaf = true
        first.model.load(URL(string: "http://localhost:\(Self.onBox)/flood.html?lines")!)
        let before = ProcessUsage.read(getpid())?.footprint ?? 0, start = Date()
        var most = before, theirs: UInt64 = 0, longest = 0.0, isAnswered = true
        while Date().timeIntervalSince(start) < 30 {
            await rest(0.5)
            most = max(most, ProcessUsage.read(getpid())?.footprint ?? 0)
            if let pid = CloudChromium.shared.pid { theirs = max(theirs, ProcessUsage.read(pid)?.footprint ?? 0) }
            let asked = Date()
            isAnswered = await other.wire.run("1+1") == "2" && isAnswered
            longest = max(longest, Date().timeIntervalSince(asked))
        }
        let grown = Double(most - before) / 1_048_576
        check(grown < 100, "flood of the gate: Tako keeps none of it", String(format: "grew by %.0f MB, the browser process at most %.0f MB", grown, Double(theirs) / 1_048_576))
        check(isAnswered && longest < 1, "flood of the gate: another agent's tools go on", ms(longest) + " at most")
        for tools in [stuck, other] { tools.wire.close(); tools.gate.close() }
        first.model.load(URL(string: "http://localhost:\(Self.onBox)/hello.html")!)
        await rest(2)
    }

    private func floodIt(_ kind: String, _ first: BrowserSurfaceView, _ second: BrowserSurfaceView, _ stage: Stage, _ ownWire: Wire) async {
        for tile in [first, second] where tile.cloudPage?.tab == nil { tile.cloudPage?.reload() }
        guard await until(30, { first.cloudPage?.tab != nil && second.cloudPage?.tab != nil }) != nil else { return check(false, "flood of \(kind): two pages open") }
        // Chromium keeps the lines for a tool that listens and doesn't take them.
        var tool: Wire?
        if kind == "console" {
            tool = await wire(first)
            check(tool != nil, "flood of console: a tool listens")
            await tool?.send("Runtime.enable")
            tool?.isDeaf = true
        }
        first.model.load(URL(string: "http://localhost:\(Self.onBox)/flood.html?\(kind)")!)
        // How long Tako's main thread is ever held up, and how large anything gets.
        var mine: UInt64 = 0, theirs: UInt64 = 0
        let hold = Hold()
        var stopped: Double?
        let start = Date()
        while Date().timeIntervalSince(start) < 25 {
            await rest(0.25)
            mine = max(mine, ProcessUsage.read(getpid())?.footprint ?? 0)
            if let pid = CloudChromium.shared.pid { theirs = max(theirs, ProcessUsage.read(pid)?.footprint ?? 0) }
            if stopped == nil, first.cloudPage?.problem != nil || first.model.terminated != nil {
                stopped = Date().timeIntervalSince(start)
                await rest(0.3)
                stage.shoot("2-flood-\(kind)")
            }
        }
        let longest = hold.end()
        tool?.close()
        // The browser process may have ended with it, and then says so on both.
        let isTold = second.cloudPage?.tab != nil || second.cloudPage?.problem != nil
        check(isTold, "flood of \(kind): the other cloud page goes on or says why not", second.cloudPage?.problem ?? "goes on")
        let what = first.cloudPage?.problem ?? (first.model.terminated != nil ? "the page was stopped: \(first.cloudPage?.stop.detail ?? "")" : "the page still runs")
        note("flood of \(kind): " + (stopped.map { String(format: "after %.1f s ", $0) } ?? "") + what)
        note(String(format: "flood of %@: Tako at most %.0f MB, the browser process %.0f MB", kind, Double(mine) / 1_048_576, Double(theirs) / 1_048_576))
        check(longest < 0.5, "flood of \(kind): Tako's main thread goes on", "held up for \(ms(longest)) at most")
        let asked = Date(), answer = await ownWire.run("1+1")
        check(answer == "2" && Date().timeIntervalSince(asked) < 1, "flood of \(kind): the user's own page goes on", ms(Date().timeIntervalSince(asked)))
        // Ends the flood where nothing else did.
        first.model.load(URL(string: "http://localhost:\(Self.onBox)/hello.html")!)
        await rest(2)
    }

    // MARK: 3. What it costs

    /// One page in a program of its own, so that two ways can be told apart. `own` is the way of the
    /// user's browsers today.
    func cost(_ kind: String, _ page: String) async {
        let stage = Stage(out: out)
        var tile: BrowserSurfaceView?
        if kind != "none" {
            let made = browser("\(page).html", cloud: kind != "own", in: whole, on: stage)
            tile = made
            guard await isUp(made, "ready", within: 60) != nil else { return check(false, "cost of \(page), \(kind): the page opens", made.cloudPage?.problem ?? made.model.title) }
        }
        if kind == "hidden" {
            // Unseen, and an agent's last call longer ago than its page is kept running for.
            tile?.isHidden = true
            await rest(CloudTile.usedFor + 5)
        } else {
            await rest(5)
        }
        let wire = tile == nil ? nil : await wire(tile!)
        let framesBefore = Int(await wire?.run("window.frames_||0") ?? "") ?? 0, before = Load.now()
        await rest(12)
        let load = Load.now().since(before), frames = (Int(await wire?.run("window.frames_||0") ?? "") ?? 0) - framesBefore
        print("COST \(page.padding(toLength: 7, withPad: " ", startingAt: 0)) \(kind.padding(toLength: 7, withPad: " ", startingAt: 0)) \(load)" + (frames > 0 ? " \(frames / 12) frames a second" : ""))
    }

    // MARK: 6. Ending

    /// Two pages; run.sh then ends this program and looks for what is left.
    func stay(quits: Bool) async {
        let stage = Stage(out: out), first = browser("hello.html", in: half(0), on: stage), second = browser("anim.html", in: half(1), on: stage)
        guard await isUp(first, "hello") != nil, await isUp(second, "ready") != nil else { return check(false, "two pages to leave behind") }
        await rest(1)
        print("STAY " + Load.tree().map(String.init).joined(separator: " "))
        fflush(stdout)
        if !quits { await rest(600) }
    }
}
