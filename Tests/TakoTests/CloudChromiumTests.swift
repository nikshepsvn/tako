import AppKit
import CefSwiftUI
import XCTest
@testable import Tako

/// The life of the cloud browsers' process, with a script in its place.
@MainActor
final class CloudChromiumTests: XCTestCase {
    /// Says it is ready, then does `loop` for each line it is sent, until its input closes.
    private func program(_ loop: String = ":", first: String = #"echo '{"page":0,"event":{"ready":{}}}'"#) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-chromium-\(UUID().uuidString)")
        try "#!/bin/sh\nread start\n\(first)\nwhile read line; do \(loop); done\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func chromium(_ program: URL, askInterval: TimeInterval = 5, measure: @escaping (pid_t) -> UInt64 = { _ in 0 }) -> CloudChromium {
        let chromium = CloudChromium(program: program, app: URL(fileURLWithPath: "/"), lingers: 0.3, askInterval: askInterval, measure: measure)
        // It stays for its profiles, which few tests end.
        addTeardownBlock { @MainActor in if let pid = chromium.pid { kill(pid, SIGKILL) } }
        return chromium
    }

    private func tile() -> CloudTile { CloudTile(model: CefWebViewModel(), size: CGSize(width: 100, height: 100), scale: 2) }
    private let address = CloudPageGuard.address(nonce: CloudPageGuard.newNonce())

    /// The bar above the page says whose it is.
    func testAPagesDropdownStaysInsideItsPage() {
        let tile = tile(), view = CefMetalHostView(remote: tile)
        tile.attach(view)
        tile.received(.dropdown(BrowserWire.Box(x: 0, y: -60, width: 100, height: 80)))
        XCTAssertEqual(view.layer?.masksToBounds, true)
        // AppKit sets a view's layer up again there.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        window.contentView?.addSubview(view)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(view.layer?.masksToBounds, true, "in a window")
        view.removeFromSuperview()
    }

    /// A click led to an error page, and the address bar's page before it couldn't be opened again.
    func testAPageCanBeOpenedAgainFromAnErrorPage() throws {
        let tile = tile(), page = try XCTUnwrap(URL(string: "http://localhost:3000/")), refused = "http://127.0.0.1:1/"
        var loaded: [String] = []
        tile.connect { if case .load(let address) = $0 { loaded.append(address) } }
        tile.opened()
        func finish(_ url: String, error: Int?) {
            tile.received(.loaded(url: url, status: nil, code: error, error: error.map { "error \($0)" }))
        }
        tile.model.load(page)
        finish(page.absoluteString, error: nil)
        tile.model.load(page)
        XCTAssertEqual(loaded, [page.absoluteString], "it is there")
        finish(refused, error: -102)
        finish(refused, error: CefFinishedLoad.aborted)
        tile.model.load(page)
        XCTAssertEqual(loaded, [page.absoluteString, page.absoluteString])
        finish(page.absoluteString, error: nil)
        XCTAssertFalse(tile.model.showsError)
    }

    private func wait(_ seconds: Double = 5, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 50) where !done() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 && errno == ESRCH }

    func testItStartsWithTheFirstPageAndEndsAfterTheLastPageAndProfile() async throws {
        let chromium = chromium(try program()), first = tile(), second = tile()
        XCTAssertFalse(chromium.isRunning, "nobody without a cloud browser pays for it")
        async let one = chromium.open(first, at: address, proxyPort: 1)
        async let two = chromium.open(second, at: address, proxyPort: 1)
        let problems = await [one, two]
        XCTAssertEqual(problems, [nil, nil])
        let pid = try XCTUnwrap(chromium.pid)
        first.close()
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(chromium.pid, pid, "one page is still open")
        second.close()
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(chromium.pid, pid, "what was signed in to is in its memory only")
        chromium.keep(only: [])
        await wait { self.isGone(pid) }
        XCTAssertTrue(isGone(pid))
        XCTAssertFalse(chromium.isRunning)
    }

    func testAPageOpenedMeanwhileKeepsIt() async throws {
        let chromium = chromium(try program()), first = tile(), second = tile()
        _ = await chromium.open(first, at: address, proxyPort: 1)
        let pid = chromium.pid
        first.close()
        chromium.keep(only: [])
        _ = await chromium.open(second, at: address, proxyPort: 1)
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(chromium.pid, pid)
        second.close()
        chromium.keep(only: [])
    }

    func testItStaysForTheSignInsOfOneBoxWhenAnothersEnd() async throws {
        let told = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-chromium-told-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: told) }
        let chromium = chromium(try program(#"echo "$line" >> "\#(told.path)""#)), first = tile(), second = tile(), third = tile()
        _ = await chromium.open(first, at: address, proxyPort: 1)
        _ = await chromium.open(second, at: address, proxyPort: 2)
        let pid = try XCTUnwrap(chromium.pid)
        first.close()
        second.close()
        chromium.keep(only: [2])
        chromium.keep(only: [2])
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(chromium.pid, pid)
        let lines = try String(contentsOf: told, encoding: .utf8).split(separator: "\n"), forgotten = lines.filter { $0.contains("forget") }
        XCTAssertEqual(lines.filter { $0.contains("\"\(address)\"") }.count, 2, "the address as it was given: \(lines)")
        XCTAssertEqual(forgotten.count, 1, "once, and only the other box's")
        XCTAssertTrue(forgotten.first?.contains(#""proxyPort":1"#) == true, "\(forgotten)")
        _ = await chromium.open(third, at: address, proxyPort: 2)
        XCTAssertEqual(chromium.pid, pid, "the page comes back to where it was signed in")
        chromium.keep(only: [])
        try await Task.sleep(for: .seconds(0.6))
        XCTAssertEqual(chromium.pid, pid, "a page is open")
        third.close()
        await wait { self.isGone(pid) }
        XCTAssertTrue(isGone(pid))
    }

    func testSignInsThatGoWithNoPageOpenAreSaid() async throws {
        let chromium = chromium(try program()), page = tile()
        var said: [String] = []
        chromium.onLostSignIns = { text, _ in said.append(text) }
        _ = await chromium.open(page, at: address, proxyPort: 1)
        page.close()
        kill(try XCTUnwrap(chromium.pid), SIGKILL)
        await wait { !said.isEmpty }
        XCTAssertEqual(said, [CloudChromium.stopped("something on this Mac ended it")])
        XCTAssertFalse(chromium.isRunning)
    }

    func testABoxsSignInsStayWhileAnAgentThereWithABrowserRuns() {
        func use(_ box: String?, on now: String?, isOver: Bool = false) -> CloudBrowsers.Use { .init(box: box, agentsBox: now, isOver: isOver) }
        XCTAssertEqual(CloudBrowsers.kept([]), [], "the browsers were closed")
        XCTAssertEqual(CloudBrowsers.kept([use("a", on: "a")]), ["a"])
        XCTAssertEqual(CloudBrowsers.kept([use("a", on: "a", isOver: true)]), [], "it ended or sleeps")
        XCTAssertEqual(CloudBrowsers.kept([use("a", on: nil)]), [], "its box stopped")
        XCTAssertEqual(CloudBrowsers.kept([use("a", on: "b")]), [], "it moved; its new box has nothing of the old one's")
        XCTAssertEqual(CloudBrowsers.kept([use("a", on: "a", isOver: true), use("a", on: "a"), use("b", on: nil)]), ["a"], "one of a box is enough")
        XCTAssertEqual(CloudBrowsers.kept([use(nil, on: nil), use(nil, on: "a")]), [], "never opened")
    }

    func testWhenItDiesEveryPageSaysSoAndTheNextOneStartsItAgain() async throws {
        let chromium = chromium(try program()), first = tile(), second = tile(), third = tile()
        var said: [String] = []
        first.onLost = { said.append($0) }
        second.onLost = { said.append($0) }
        _ = await chromium.open(first, at: address, proxyPort: 1)
        _ = await chromium.open(second, at: address, proxyPort: 1)
        let pid = try XCTUnwrap(chromium.pid)
        kill(pid, SIGKILL)
        await wait { said.count == 2 }
        XCTAssertEqual(said, Array(repeating: CloudChromium.stopped("something on this Mac ended it"), count: 2))
        XCTAssertTrue(first.isClosed && second.isClosed)
        XCTAssertNil(first.model.remote)
        let problem = await chromium.open(third, at: address, proxyPort: 1)
        XCTAssertNil(problem)
        XCTAssertNotEqual(chromium.pid, pid)
        third.close()
    }

    /// Its folder can't be removed here, so clearing it away takes the longest it may: a second.
    func testClearingAwayDoesntHoldUpTheMainThread() async throws {
        let notes = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-chromium-folder-\(UUID().uuidString)")
        let first = #"folder=$(echo "$start" | sed -e 's/\\\//\//g' -e 's/.*"folder":"//' -e 's/".*//'); mkdir -p "$folder/a/b"; chmod 500 "$folder/a"; echo "$folder" > "\#(notes.path)"; echo '{"page":0,"event":{"ready":{}}}'"#
        let chromium = chromium(try program(first: first)), page = tile()
        var isLost = false, longest = 0.0, last = Date()
        page.onLost = { _ in isLost = true }
        let problem = await chromium.open(page, at: address, proxyPort: 1)
        XCTAssertNil(problem)
        let folder = try String(contentsOf: notes, encoding: .utf8).trimmingCharacters(in: .newlines)
        XCTAssertNotNil(BrowserFolder.checked(folder), folder)
        let ticker = Timer(timeInterval: 0.005, repeats: true) { _ in
            MainActor.assumeIsolated {
                longest = max(longest, Date().timeIntervalSince(last))
                last = Date()
            }
        }
        RunLoop.main.add(ticker, forMode: .common)
        last = Date()
        kill(try XCTUnwrap(chromium.pid), SIGKILL)
        try await Task.sleep(for: .seconds(1.5))
        ticker.invalidate()
        XCTAssertTrue(isLost)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder), "or this showed nothing")
        XCTAssertLessThan(longest, 0.3, "the main thread was held for \(Int(longest * 1000)) ms")
        chmod(folder + "/a", 0o700)
        try FileManager.default.removeItem(atPath: folder)
        try FileManager.default.removeItem(at: notes)
    }

    /// The process removes it with all that is in it, so nothing else may pass for it.
    func testOnlyAFolderOfTakosIsRemoved() throws {
        let files = FileManager.default, mine = BrowserFolder.new(), inside = mine.appendingPathComponent(BrowserFolder.new().lastPathComponent)
        try files.createDirectory(at: inside, withIntermediateDirectories: true)
        let link = BrowserFolder.new(), temporary = mine.deletingLastPathComponent().path, plain = temporary + "/some-folder-\(UUID().uuidString)"
        try files.createSymbolicLink(at: link, withDestinationURL: mine)
        try files.createDirectory(atPath: plain, withIntermediateDirectories: false)
        let file = BrowserFolder.new()
        try Data().write(to: file)
        defer { for path in [link.path, file.path, plain, mine.path] { try? files.removeItem(atPath: path) } }

        let real = try XCTUnwrap(BrowserFolder.checked(mine.path))
        XCTAssertTrue(real.hasSuffix("/" + mine.lastPathComponent))
        XCTAssertEqual(BrowserFolder.checked(real), real)
        let name = mine.lastPathComponent
        for path in ["", "/", ".", "..", "/..", NSHomeDirectory(), temporary, temporary + "/", mine.path + "/", mine.path + "/..", mine.path + "/../" + name, name, "./" + name,
                     link.path, file.path, plain, inside.path, link.path + "/" + inside.lastPathComponent, BrowserFolder.new().path, NSHomeDirectory() + "/" + name] {
            XCTAssertNil(BrowserFolder.checked(path), path)
        }
        XCTAssertNil(BrowserFolder.checked(mine.path, temporary: "/"))
    }

    /// Tako's own connection to a page ends a moment before Chromium does.
    func testAPageTakoLostItsHoldOnSaysWhatHappened() async throws {
        let closes = #"case $line in *close*) echo '{"page":1,"event":{"closed":{}}}';; esac"#
        for (loop, isKilled, wanted) in [(closes, false, "Chromium closed the page."), (":", true, CloudChromium.stopped("something on this Mac ended it"))] {
            let chromium = chromium(try program(loop)), page = tile()
            var said: [String] = []
            page.onLost = { said.append($0) }
            _ = await chromium.open(page, at: address, proxyPort: 1)
            chromium.letGo(page)
            XCTAssertFalse(page.isClosed, "it doesn't go without a word")
            if isKilled, let pid = chromium.pid { kill(pid, SIGKILL) }
            await wait { !said.isEmpty }
            XCTAssertEqual(said, [wanted])
            page.close()
        }
    }

    func testOneThatStopsAnsweringIsEnded() async throws {
        let answers = #"case $line in *areYouThere*) echo '{"page":0,"event":{"alive":{}}}';; esac"#
        for (loop, isLost) in [(answers, false), (":", true)] {
            let chromium = chromium(try program(loop), askInterval: 0.1), page = tile()
            var lost = false
            page.onLost = {
                lost = true
                XCTAssertTrue($0.contains("didn't answer"), $0)
            }
            _ = await chromium.open(page, at: address, proxyPort: 1)
            await wait(isLost ? 5 : 1.5) { lost }
            XCTAssertEqual(lost, isLost, loop)
            page.close()
        }
    }

    /// Caches are kept in its memory, and nothing stopped a page from filling them.
    func testTheBoxThatStoresTheMostGoesAndTheOthersStay() async throws {
        let told = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-chromium-told-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: told) }
        var size: UInt64 = 700 << 20, said: [Int: String] = [:], ended: [UInt16?] = []
        let chromium = chromium(try program(#"echo "$line" >> "\#(told.path)""#), measure: { _ in size })
        chromium.onLostSignIns = { ended.append($1) }
        let tiles = [tile(), tile(), tile()], mb: UInt64 = 1 << 20
        for (number, tile) in tiles.enumerated() { tile.onLost = { said[number] = $0 } }
        // Both tabs of the first box know its site; what it stores counts once.
        tiles[0].stored = { ["https://a.test": 300 * mb] }
        tiles[1].stored = { ["https://a.test": 300 * mb] }
        tiles[2].stored = { ["https://a.test": 200 * mb, "https://b.test": 250 * mb] }
        for (tile, box) in zip(tiles, [1, 1, 2] as [UInt16]) { _ = await chromium.open(tile, at: address, proxyPort: box) }
        let pid = try XCTUnwrap(chromium.pid)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(said, [:], "below the limit")
        size = 1100 << 20
        await wait { !said.isEmpty }
        size = 600 << 20
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(said, [2: CloudChromium.tooLarge(1100 << 20, stored: 450 * mb)])
        XCTAssertTrue(said[2]?.contains("1100 MB") == true && said[2]?.contains("450 MB") == true, said[2] ?? "")
        XCTAssertEqual(ended, [2])
        XCTAssertTrue(tiles[2].isClosed && !tiles[0].isClosed && !tiles[1].isClosed)
        XCTAssertEqual(chromium.pid, pid)
        let forgotten = try String(contentsOf: told, encoding: .utf8).split(separator: "\n").filter { $0.contains("forget") }
        XCTAssertEqual(forgotten.count, 1)
        XCTAssertTrue(forgotten.first?.contains(#""proxyPort":2"#) == true, "\(forgotten)")
    }

    func testWhatAClosedPageStoredIsItsBoxs() async throws {
        var size: UInt64 = 900 << 20, ended: [UInt16?] = [], isLost = false
        let chromium = chromium(try program(), measure: { _ in size }), first = tile(), second = tile()
        chromium.onLostSignIns = { ended.append($1) }
        first.stored = { ["https://a.test": 800 << 20] }
        second.stored = { ["https://a.test": 200 << 20] }
        second.onLost = { _ in isLost = true }
        _ = await chromium.open(first, at: address, proxyPort: 1)
        _ = await chromium.open(second, at: address, proxyPort: 2)
        try await Task.sleep(for: .seconds(1.2))
        first.close()
        size = 1100 << 20
        await wait { !ended.isEmpty }
        size = 0
        XCTAssertEqual(ended, [1])
        XCTAssertFalse(isLost)
    }

    func testOneThatStaysTooLargeIsEnded() async throws {
        for (size, seconds) in [(CloudChromium.farTooMuch, 2.0), (CloudChromium.mostMemory, 8)] {
            let chromium = chromium(try program(), measure: { _ in size }), page = tile()
            var said: [String] = []
            page.onLost = { said.append($0) }
            _ = await chromium.open(page, at: address, proxyPort: 1)
            await wait(seconds) { !chromium.isRunning }
            XCTAssertFalse(chromium.isRunning, "\(size)")
            XCTAssertEqual(said.count, 1)
        }
    }

    func testWhoseMemoryItIs() {
        let mb: UInt64 = 1 << 20, now = Date(), used: [UInt16: Date] = [1: now, 2: now.addingTimeInterval(-9), 3: .distantPast]
        XCTAssertEqual(CloudChromium.largest([1: 200 * mb, 2: 500 * mb, 3: 300 * mb], lastUsed: used), 2)
        XCTAssertEqual(CloudChromium.largest([2: 20 * mb], lastUsed: used), 1, "too little to be the reason")
        XCTAssertEqual(CloudChromium.largest([:], lastUsed: [2: now, 3: .distantPast]), 2)
        XCTAssertNil(CloudChromium.largest([:], lastUsed: [:]))
    }

    func testATileSaysWhyItStopped() {
        func why(_ status: Int32, _ isSignal: Bool, _ memory: UInt64 = 0) -> String { CloudChromiumEnd(status: status, isSignal: isSignal).why(lastFootprint: memory) }
        XCTAssertEqual(why(SIGTRAP, true), "it crashed (signal 5)")
        XCTAssertEqual(why(SIGKILL, true), "something on this Mac ended it")
        XCTAssertEqual(why(1, false), "it ended by itself (code 1)")
        XCTAssertEqual(why(SIGTRAP, true, 3 << 30), "it had grown to 3.0 GB of memory")
    }

    func testAStartThatFailsSaysWhy() async throws {
        let failing = chromium(try program(first: #"echo '{"page":0,"event":{"failed":{"_0":"no framework"}}}'"#))
        let said = await failing.open(tile(), at: address, proxyPort: 1)
        XCTAssertTrue(said?.contains("no framework") == true, said ?? "nil")
        XCTAssertFalse(failing.isRunning)
        let ending = await chromium(try program(first: "exit 1")).open(tile(), at: address, proxyPort: 1)
        XCTAssertNotNil(ending)
        let missing = await chromium(URL(fileURLWithPath: "/nowhere")).open(tile(), at: address, proxyPort: 1)
        XCTAssertNotNil(missing)
    }

    /// It is told nothing of the user's: not even in its environment.
    func testItGetsNoEnvironmentOfTakos() async throws {
        setenv("TAKO_TEST_SECRET", "hidden", 1)
        defer { unsetenv("TAKO_TEST_SECRET") }
        let list = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: list) }
        let chromium = chromium(try program(first: #"env | cut -d= -f1 > '\#(list.path)'; echo '{"page":0,"event":{"ready":{}}}'"#)), page = tile()
        _ = await chromium.open(page, at: address, proxyPort: 1)
        let names = Set(try String(contentsOf: list, encoding: .utf8).split(separator: "\n").map(String.init))
        // The shell adds the last three itself.
        XCTAssertTrue(names.isSubset(of: ["PATH", "HOME", "TMPDIR", "MallocNanoZone", "__CF_USER_TEXT_ENCODING", "PWD", "SHLVL", "_"]), "\(names)")
        page.close()
    }

    func testEveryMessageComesBackAsItWas() throws {
        let commands: [BrowserWire.Command] = [
            .open(address: "https://a.b/\n", proxyPort: 65_535, frame: .init()), .forget(proxyPort: 1), .reload(fresh: true), .find("ü", forward: false),
            .attention(isShown: true, isUsed: false), .button(.right, isDown: true, x: 1.5, y: 2, clicks: 2, modifiers: 3),
            .key(.init(kind: .character, modifiers: 1, windowsCode: 65, nativeCode: 0, character: 97, plainCharacter: 97)),
            .key(.init(kind: .down, modifiers: 128, windowsCode: 37, nativeCode: 123, character: 0xF702, plainCharacter: 0xF702, commands: ["moveToLeftEndOfLine"])),
            .compose("に", selection: .init(NSRange(location: 0, length: 1)), replacing: .init(NSRange(location: NSNotFound, length: 0))), .chose(nil), .chose(114)]
        for command in commands {
            let line = BrowserWire.line(BrowserWire.ToBrowser(page: 3, command: command))
            XCTAssertEqual(line.filter { $0 == 0x0a }.count, 1, "one line each")
            let back = try JSONDecoder().decode(BrowserWire.ToBrowser.self, from: line)
            XCTAssertEqual("\(back)", "\(BrowserWire.ToBrowser(page: 3, command: command))")
        }
        XCTAssertEqual(BrowserWire.Span(NSRange(location: NSNotFound, length: 0)).range.location, NSNotFound)
        for cursor in BrowserWire.Cursor.allCases { XCTAssertNotNil(cursor.type) }
    }

    func testAPagesMenuComesUpOnlyForTheUsersClick() {
        let tile = tile()
        var sent: [String] = []
        tile.connect { sent.append("\($0)") }
        tile.received(.menu([CefMenuItem(label: "Copy", commandID: 113)], x: 1, y: 1))
        XCTAssertEqual(sent, ["chose(nil)"], "an agent's right-click shows the user nothing")
    }

    func testMenusLoseSeparatorsThatSeparateNothing() {
        let line = CefMenuItem(label: "", commandID: -1, isSeparator: true), copy = CefMenuItem(label: "Copy", commandID: 113)
        XCTAssertEqual(CefMenuItem.tidied([line, copy, line, line, copy, line]), [copy, line, copy])
        XCTAssertEqual(CefMenuItem.tidied([line]), [])
    }
}
