import XCTest
@testable import Tako

/// The agents' browser: what opening a page reports, which page a number means, the tools offered,
/// and a hidden page keeping its size.
final class BrowserToolTests: XCTestCase {
    private var folder = ""

    override func setUpWithError() throws {
        folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("browser-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: folder + "/out", withIntermediateDirectories: true)
        try "<h1>hi</h1>".write(toFile: folder + "/out/report.html", atomically: true, encoding: .utf8)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    // MARK: - Opening

    func testAMissingFileIsAnErrorNeverASearch() {
        func resolve(_ target: String) -> Result<String, MCPToolError> { BrowserTarget.resolve(target, cwd: folder) }
        func refusal(_ target: String) -> String {
            if case .failure(let error) = resolve(target) { return error.message }
            return ""
        }
        XCTAssertTrue(refusal("out/nope.html").hasPrefix("no file at \(folder)/out/nope.html"), refusal("out/nope.html"))
        XCTAssertTrue(refusal("report.html").hasPrefix("no file at "), "a missing file, not a site called report.html")
        XCTAssertTrue(refusal("/none/x").hasPrefix("no file at /none/x"))
        XCTAssertTrue(refusal("file:///none/x.html").hasPrefix("no file at /none/x.html"))
        XCTAssertTrue(refusal("best pizza near me").hasPrefix("no file at "), "words are not searched for")
        XCTAssertTrue(refusal("out").contains("is a folder"))
        XCTAssertTrue(refusal("javascript://x").hasPrefix("can't open "))
        XCTAssertTrue(refusal(" ").hasPrefix("pass target"))
        XCTAssertTrue((try? resolve("out/report.html").get())?.hasPrefix("file://") == true)
        XCTAssertEqual(try? resolve(":3000/admin").get(), "http://localhost:3000/admin")
        for address in ["localhost:3000", "example.com/docs", "https://example.com/a.html", "about:blank"] {
            XCTAssertEqual(try? resolve(address).get(), address)
        }
    }

    func testTheReplyIsThePageThatLoadedOrWhyNot() {
        func report(_ load: BrowserLoad) -> ControlResponse { load.report(in: "alpha") }
        let page = BrowserLoad(address: "http://localhost:3000/", title: "Shop", ended: true, error: nil, status: 200)
        XCTAssertEqual(report(page).text, "showing \"Shop\" at http://localhost:3000/ in @alpha")
        var refused = page
        refused.error = "ERR_CONNECTION_REFUSED"
        XCTAssertFalse(report(refused).ok)
        XCTAssertTrue(report(refused).error?.contains("nothing is listening there") == true)
        var missing = page
        missing.status = 404
        XCTAssertEqual(report(missing).error, "http://localhost:3000/ answered HTTP 404; @alpha shows that error page")
        var slow = page
        slow.ended = false
        XCTAssertTrue(report(slow).text?.contains("still loading") == true)
    }

    func testOnlyThePagesOwnLoadAnswers() {
        let request = BrowserLoad.Request(page: "http://localhost:3000", shown: "http://localhost:3000/old", after: 4)
        func answered(_ url: String, number: Int = 5, aborted: Bool = false) -> Bool { request.isAnswered(number: number, url: url, aborted: aborted) }
        XCTAssertTrue(answered("http://localhost:3000/"))
        XCTAssertTrue(answered("http://localhost:3000/login"), "a redirect")
        XCTAssertFalse(answered("http://localhost:3000/", number: 4), "it ended before the page was asked for")
        XCTAssertFalse(answered("about:blank"), "a new tab's first page")
        XCTAssertFalse(answered("about:blank#tako-0"), "a cloud browser's, whichever way the address shown is written")
        XCTAssertFalse(answered("http://localhost:3000/old"), "the page shown before")
        XCTAssertFalse(answered("http://localhost:3000/other", aborted: true))
        XCTAssertTrue(answered("http://localhost:3000/", aborted: true), "a download")
    }

    @MainActor
    func testAHiddenPageKeepsASizeItCanBeClickedIn() {
        let shown = NSSize(width: 640, height: 400)
        XCTAssertEqual(BrowserSurfaceView.pageSize(.zero, current: shown, offScreen: true), shown)
        XCTAssertEqual(BrowserSurfaceView.pageSize(.zero, current: .zero, offScreen: true), BrowserSurfaceView.defaultSize)
        XCTAssertEqual(BrowserSurfaceView.pageSize(.zero, current: shown, offScreen: false), .zero, "on screen it follows its tile")
        XCTAssertEqual(BrowserSurfaceView.pageSize(shown, current: .zero, offScreen: true), shown)
    }

    // MARK: - Pages

    /// Opening a tab restarts the server, which numbers its pages afresh.
    func testAPageNumberKeepsTheMeaningItWasToldWith() {
        var pages = BrowserPages()
        pages.current = [1: "alpha", 2: "bravo"]
        pages.tell()
        pages.current = [1: "bravo", 2: "charlie", 3: "alpha"]
        XCTAssertEqual(try? pages.resolve(1).get(), 3, "@alpha, not whoever is page 1 now")
        XCTAssertEqual(try? pages.resolve("2").get(), 1)
        XCTAssertEqual(try? pages.resolve("@charlie").get(), 2)
        pages.current = [1: "bravo"]
        guard case .failure(let error) = pages.resolve(1) else { return XCTFail("acted on another page") }
        XCTAssertTrue(error.message.contains("@alpha isn't an open") && error.message.contains("1 @bravo"), error.message)
    }

    // MARK: - Tools

    func testTheOfferedListKeepsWhatAgentsNeed() throws {
        let captured = try capturedBrowserTools()
        let offered = BrowserToolList.offered(captured)
        func schema(_ name: String) -> [String: Any]? { offered.tools.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any] }
        func properties(_ name: String) -> [String: Any] { schema(name)?["properties"] as? [String: Any] ?? [:] }
        XCTAssertGreaterThan(offered.tools.count, 20)
        XCTAssertNil(schema("resize_page"))
        XCTAssertNil(schema("lighthouse_audit"))
        XCTAssertEqual(schema("click")?["required"] as? [String], ["uid"])
        XCTAssertEqual(schema("close_page")?["required"] as? [String], ["pageId"])
        XCTAssertNil(properties("new_page")["isolatedContext"])
        XCTAssertTrue(offered.pageScoped.isSuperset(of: ["click", "performance_start_trace", "take_heapsnapshot"]))
        XCTAssertFalse(offered.pageScoped.contains("close_page"))
        // Shortening drops words, never an argument or an option.
        for tool in captured {
            let name = tool["name"] as? String ?? ""
            guard name != "new_page", schema(name) != nil,
                  let before = (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: [String: Any]] else { continue }
            XCTAssertEqual(Set(properties(name).keys), Set(before.keys), name)
            for (key, value) in before {
                XCTAssertEqual((properties(name)[key] as? [String: Any])?["enum"] as? [String], value["enum"] as? [String], "\(name).\(key)")
            }
        }
    }

    func testProfilingActionsReachTheOriginalTools() {
        let call: [String: Any] = ["name": "performance", "arguments": ["action": "insight", "insightName": "LCPBreakdown"]]
        let params = try? BrowserToolList.unfolded(call).get()
        XCTAssertEqual(params?["name"] as? String, "performance_analyze_insight")
        XCTAssertEqual(params?["arguments"] as? [String: String], ["insightName": "LCPBreakdown"])
        XCTAssertEqual((try? BrowserToolList.unfolded(["name": "lighthouse_audit"]).get())?["name"] as? String, "lighthouse_audit")
        XCTAssertThrowsError(try BrowserToolList.unfolded(["name": "performance"]).get())
        XCTAssertThrowsError(try BrowserToolList.unfolded(["name": "resize_page"]).get()) { error in
            XCTAssertTrue((error as? MCPToolError)?.message.contains("emulate") == true)
        }
    }

    func testAClickThatTimedOutSaysWhatToTry() {
        let error = "The element did not become interactive within the configured timeout."
        XCTAssertTrue(BrowserToolList.inputAdvice(tool: "click", error: error)?.contains("el.click()") == true)
        XCTAssertFalse(BrowserToolList.inputAdvice(tool: "hover", error: error)?.contains("el.click()") == true)
        XCTAssertNil(BrowserToolList.inputAdvice(tool: "click", error: "No such uid"))
        XCTAssertNil(BrowserToolList.inputAdvice(tool: "navigate_page", error: error))
    }
}
