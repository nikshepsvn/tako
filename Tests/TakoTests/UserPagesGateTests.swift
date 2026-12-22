import XCTest
@testable import Tako

/// What a local agent's chrome-devtools-mcp sees of Tako's Chromium: the user's pages, and no sign
/// of those of agents on cloud boxes.
final class UserPagesGateTests: XCTestCase {
    private func info(_ id: String, _ type: String, _ context: String?, url: String = "https://a.test") -> [String: Any] {
        var info: [String: Any] = ["targetId": id, "type": type, "url": url]
        info["browserContextId"] = context
        return ["targetInfo": info]
    }

    private func event(_ method: String, _ params: [String: Any]) -> [String: Any] { ["method": method, "params": params] }

    /// Past the point where Chromium named the user's profile, "user".
    private func openGate() -> UserPagesGate {
        var gate = UserPagesGate()
        let asked = gate.opening()
        XCTAssertEqual(asked["method"] as? String, "Target.getBrowserContexts")
        _ = gate.fromBrowser(["id": asked["id"] ?? 0, "result": ["browserContextIds": ["box"], "defaultBrowserContextId": "user"]])
        return gate
    }

    /// As chrome-devtools-mcp connects: it asks for the targets, then to be attached to all. The
    /// user's tab T1 with page P1 is open, and a cloud agent's T2 with P2.
    private func attachedGate() -> UserPagesGate {
        var gate = openGate()
        _ = gate.fromClient(["id": 1, "method": "Target.setDiscoverTargets", "params": ["discover": true, "filter": [[String: Any]()]]])
        for (id, type, context) in [("T1", "tab", "user"), ("P1", "page", "user"), ("T2", "tab", "box"), ("P2", "page", "box")] {
            XCTAssertEqual(gate.fromBrowser(event("Target.targetCreated", info(id, type, context))).pass, context == "user", id)
        }
        let out = gate.fromClient(["id": 2, "method": "Target.setAutoAttach",
                                   "params": ["autoAttach": true, "flatten": true, "waitForDebuggerOnStart": true, "filter": [["type": "page", "exclude": true], [:]]]])
        XCTAssertFalse(out.pass, "Chromium would attach to every page there is")
        XCTAssertEqual(out.toBrowser.map { ($0["params"] as? [String: Any])?["targetId"] as? String }, ["T1"])
        XCTAssertTrue(gate.fromBrowser(event("Target.attachedToTarget", info("T1", "tab", "user").merging(["sessionId": "S1"]) { $1 })).pass)
        let answered = gate.fromBrowser(["id": out.toBrowser.first?["id"] ?? 0, "result": ["sessionId": "S1"]])
        XCTAssertFalse(answered.pass, "the gate's own command")
        XCTAssertEqual(answered.toClient.first?["id"] as? Int, 2, "setAutoAttach is answered once all are attached")
        return gate
    }

    func testNothingIsShownUntilChromiumNamesTheUsersProfile() {
        var gate = UserPagesGate()
        let asked = gate.opening()
        let early = gate.fromClient(["id": 1, "method": "Target.setDiscoverTargets", "params": ["discover": true]])
        XCTAssertFalse(early.pass)
        XCTAssertTrue(early.toBrowser.isEmpty && early.toClient.isEmpty)
        XCTAssertFalse(gate.fromBrowser(event("Target.targetCreated", info("T1", "tab", "user"))).pass)
        let named = gate.fromBrowser(["id": asked["id"] ?? 0, "result": ["defaultBrowserContextId": "user"]])
        XCTAssertEqual(named.toBrowser.map { $0["method"] as? String }, ["Target.setDiscoverTargets"], "what waited goes on")

        var unnamed = UserPagesGate()
        let question = unnamed.opening()
        _ = unnamed.fromBrowser(["id": question["id"] ?? 0, "result": ["browserContextIds": [String]()]])
        XCTAssertTrue(unnamed.failed, "without a name nothing can be told apart, so nothing is let through")
        XCTAssertFalse(unnamed.fromClient(["id": 1, "method": "Browser.getVersion"]).pass)
    }

    func testACloudPageNeverExistsForALocalAgent() {
        var gate = attachedGate()
        for method in ["Target.targetCreated", "Target.targetInfoChanged"] {
            XCTAssertFalse(gate.fromBrowser(event(method, info("P2", "page", "box"))).pass)
            XCTAssertFalse(gate.fromBrowser(event(method, info("P3", "page", nil))).pass, "one of no known profile is left out too")
            XCTAssertTrue(gate.fromBrowser(event(method, info("P1", "page", "user"))).pass)
        }
        // Opened later: the user's is attached to, a cloud agent's isn't.
        XCTAssertTrue(gate.fromBrowser(event("Target.targetCreated", info("T4", "tab", "box"))).toBrowser.isEmpty)
        let later = gate.fromBrowser(event("Target.targetCreated", info("T5", "tab", "user")))
        XCTAssertEqual((later.toBrowser.first?["params"] as? [String: Any])?["targetId"] as? String, "T5")
        // Whatever a page of a box does ends in events the agent never gets.
        XCTAssertFalse(gate.fromBrowser(event("Target.attachedToTarget", info("T2", "tab", "box").merging(["sessionId": "S2"]) { $1 })).pass)
        XCTAssertFalse(gate.fromBrowser(["method": "Runtime.consoleAPICalled", "sessionId": "S2", "params": [:]]).pass)
        XCTAssertFalse(gate.fromBrowser(event("Target.targetCrashed", ["targetId": "P2"])).pass)
        // The list.
        let listing = gate.fromClient(["id": 7, "method": "Target.getTargets"])
        XCTAssertEqual(listing.toBrowser.count, 1)
        let listed = gate.fromBrowser(["id": 7, "result": ["targetInfos": [info("P1", "page", "user")["targetInfo"]!, info("P2", "page", "box")["targetInfo"]!]]])
        let infos = (listed.toClient.first?["result"] as? [String: Any])?["targetInfos"] as? [[String: Any]]
        XCTAssertEqual(infos?.compactMap { $0["targetId"] as? String }, ["P1"])
    }

    /// A page names its workers, at any length, and a message past the limit ends the connection.
    func testChromiumIsntAskedAboutWorkers() {
        var gate = openGate()
        func types(_ out: DevToolsOutput) -> [String]? {
            ((out.toBrowser.first?["params"] as? [String: Any])?["filter"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
        }
        XCTAssertEqual(types(gate.fromClient(["id": 1, "method": "Target.setAutoAttach", "params": ["autoAttach": true, "flatten": true]])), ["browser", "tab", "page", "iframe", "service_worker"])
        XCTAssertEqual(types(gate.fromClient(["id": 2, "method": "Target.setDiscoverTargets", "params": ["discover": true, "filter": [[String: Any]()]]])), ["browser", "tab", "page", "iframe", "service_worker"])
        XCTAssertEqual(types(gate.fromClient(["id": 3, "method": "Target.getTargets"])), ["page", "iframe", "service_worker"], "Chromium's own default leaves tabs out")
        XCTAssertEqual(types(gate.fromClient(["id": 4, "method": "Target.getTargets", "params": ["filter": [["type": "worker"], ["type": "tab"]]]])), ["tab"])
    }

    func testThereIsNoWayRoundTheGate() {
        var gate = attachedGate()
        for (method, params) in [
            ("Target.attachToTarget", ["targetId": "P2", "flatten": true]), ("Target.attachToTarget", ["targetId": "P1"]),
            ("Target.getTargetInfo", ["targetId": "P2"]), ("Target.activateTarget", ["targetId": "P2"]), ("Target.closeTarget", ["targetId": "P2"]),
            ("Target.getDevToolsTarget", ["targetId": "P2"]), ("Target.openDevTools", ["targetId": "P2"]), ("Target.autoAttachRelated", ["targetId": "P2"]),
            ("Target.attachToBrowserTarget", [:]), ("Target.exposeDevToolsProtocol", ["targetId": "P1"]), ("Target.createBrowserContext", [:]),
            ("Target.disposeBrowserContext", ["browserContextId": "box"]), ("Target.createTarget", ["url": "about:blank", "browserContextId": "box"]),
            ("Target.sendMessageToTarget", ["targetId": "P2", "message": "{}"]), ("Target.detachFromTarget", ["sessionId": "S2"]),
            ("Target.setAutoAttach", ["autoAttach": true]), ("Browser.close", [:]), ("Browser.crash", [:]), ("Browser.setDownloadBehavior", ["browserContextId": "box"]),
            ("Browser.grantPermissions", [:]), ("Storage.getCookies", ["browserContextId": "box"]), ("SystemInfo.getProcessInfo", [:]), ("Something.new", [:]),
        ] as [(String, [String: Any])] {
            let out = gate.fromClient(["id": 10, "method": method, "params": params])
            XCTAssertFalse(out.pass, method)
            XCTAssertTrue(out.toBrowser.isEmpty, method)
            XCTAssertNotNil(out.toClient.first?["error"], method)
        }
        // Nor through a page of the user's.
        for (method, params) in [
            ("Target.attachToTarget", ["targetId": "P2", "flatten": true]), ("Target.attachToBrowserTarget", [:]), ("Target.exposeDevToolsProtocol", ["targetId": "P2"]),
            ("Target.getTargets", [:]), ("Target.setDiscoverTargets", ["discover": true]), ("Target.getTargetInfo", ["targetId": "P2"]), ("Target.setAutoAttach", ["autoAttach": true]),
            ("Browser.getWindowForTarget", ["targetId": "P2"]), ("Browser.close", [:]),
        ] as [(String, [String: Any])] {
            XCTAssertFalse(gate.fromClient(["id": 11, "method": method, "sessionId": "S1", "params": params]).pass, method)
        }
        for number in [1_500_000_001, -1] { XCTAssertFalse(gate.fromClient(["id": number, "method": "Browser.getVersion"]).pass, "the gate's own numbers can't be taken") }
        XCTAssertFalse(gate.fromClient(["id": 12, "method": "Runtime.evaluate", "sessionId": "S2", "params": [:]]).pass)
    }

    func testTheUsersOwnPagesWorkAsBefore() {
        var gate = attachedGate()
        for (method, params) in [
            ("Runtime.evaluate", ["expression": "1"]), ("Page.navigate", ["url": "file:///tmp/a.html"]), ("DOM.setFileInputFiles", ["files": ["/tmp/a"]]), ("Tracing.start", [:]),
            ("Storage.clearDataForOrigin", [:]), ("IO.read", [:]), ("Browser.getWindowForTarget", [:]), ("Browser.setContentsSize", [:]), ("Target.setAutoAttach", ["autoAttach": true, "flatten": true]),
        ] as [(String, [String: Any])] {
            XCTAssertTrue(gate.fromClient(["id": 20, "method": method, "sessionId": "S1", "params": params]).pass, method)
        }
        // A frame, or a worker, found through one of them.
        XCTAssertTrue(gate.fromBrowser(["method": "Target.attachedToTarget", "sessionId": "S1", "params": ["sessionId": "S3", "targetInfo": ["targetId": "F", "type": "iframe"]]]).pass)
        XCTAssertTrue(gate.fromClient(["id": 21, "method": "Runtime.evaluate", "sessionId": "S3", "params": [:]]).pass)
        XCTAssertTrue(gate.fromBrowser(["id": 21, "sessionId": "S3", "result": [:]]).pass)
        XCTAssertTrue(gate.fromBrowser(event("Target.detachedFromTarget", ["sessionId": "S3"])).pass)
        XCTAssertFalse(gate.fromClient(["id": 22, "method": "Runtime.evaluate", "sessionId": "S3", "params": [:]]).pass)
    }

    func testALargeAnswerIsKnownByItsEnds() {
        var gate = attachedGate()
        let session = String(repeating: "A", count: 32)
        _ = gate.fromBrowser(["method": "Target.attachedToTarget", "sessionId": "S1", "params": ["sessionId": session, "targetInfo": ["targetId": "P1"]]])
        XCTAssertTrue(gate.isPageAnswer(Data(#"{"id":3,"result":{"data":"xx"},"sessionId":"\#(session)"}"#.utf8)))
        for text in [
            #"{"id":3,"result":{"data":"xx"},"sessionId":"\#(String(repeating: "B", count: 32))"}"#, #"{"id":3,"result":{"targetInfos":[]}}"#,
            #"{"method":"Target.targetCreated","params":{"title":"\",\"sessionId\":\"\#(session)\"}"}}"#, #"{"method":"X","sessionId":"\#(session)"}"#,
        ] { XCTAssertFalse(gate.isPageAnswer(Data(text.utf8)), text) }
    }
}
