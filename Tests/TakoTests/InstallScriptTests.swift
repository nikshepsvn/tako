import XCTest

/// The shell functions behind scripts/install.sh, run against stand-ins in a temporary folder. The
/// scripts themselves are never run here.
final class InstallScriptTests: XCTestCase {
    private var folder: URL!
    private let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("scripts")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("install-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// Runs `body` in the temporary folder with install-lib.sh loaded, under install.sh's `set -e`.
    private func sh(_ body: String, input: String = "") throws -> (code: Int32, output: String) {
        let process = Process(), output = Pipe(), stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "set -e; . \"$0\"; \(body)", scripts.appendingPathComponent("install-lib.sh").path]
        process.currentDirectoryURL = folder
        process.standardOutput = output
        process.standardError = output
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func app(_ name: String, says text: String) throws {
        let contents = folder.appendingPathComponent(name).appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: contents.appendingPathComponent("version"))
    }

    private func version(_ name: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent("\(name)/Contents/version"), encoding: .utf8)
    }

    func testOnlyAgentsWithSomethingToLoseHoldAnInstall() throws {
        let sessions = """
        [{"label":"a","kind":"claude","state":"idle"},{"label":"b","kind":"codex","state":"asleep","subagents":2},
         {"label":"c","kind":"claude","state":"exited"},{"label":"d","kind":"claude","state":"failed"},
         {"label":"web","kind":"server","state":"running"},{"label":"e","kind":"agy","state":"working"},
         {"label":"f","kind":"claude","state":"needs-input"},{"label":"g","kind":"claude","state":"idle","subagents":1},
         {"label":"h","kind":"claude","state":"idle","subagents":1}]
        """
        let busy = try sh("IGNORE_SUBAGENTS=h; busy_agents", input: sessions)
        XCTAssertEqual(busy.output, "@e working\n@f needs-input\n@g idle +subagents")
        XCTAssertEqual(try sh("busy_agents", input: "ht: no answer").output, "(Tako not answering)")
        XCTAssertEqual(try sh("busy_agents", input: "[]").output, "")
    }

    func testTheOldAppIsKeptAndTheNewOneTakesItsPlace() throws {
        try app("Tako.app", says: "old")
        try app("Built.app", says: "new")
        XCTAssertEqual(try sh("stage_app Built.app Tako.app").code, 0)
        XCTAssertEqual(version("Tako.app"), "old", "staging leaves the running app alone")
        XCTAssertEqual(try sh("swap_app Tako.app").code, 0)
        XCTAssertEqual(version("Tako.app"), "new")
        XCTAssertEqual(version("Tako.app.previous"), "old")
        XCTAssertNil(version("Tako.app.new"))
        XCTAssertEqual(try sh("restore_previous Tako.app").code, 0)
        XCTAssertEqual(version("Tako.app"), "old")
        XCTAssertEqual(version("Tako.app.failed"), "new")
    }

    func testAFailedSwapPutsTheOldAppBack() throws {
        try app("Tako.app", says: "old")
        try app("Tako.app.new", says: "new")
        let failing = "mv() { case \"$1\" in *.new) return 1 ;; *) command mv \"$@\" ;; esac; }; "
        XCTAssertEqual(try sh(failing + "if swap_app Tako.app; then exit 0; else exit 9; fi").code, 9)
        XCTAssertEqual(version("Tako.app"), "old")
        XCTAssertNotEqual(try sh("stage_app Missing.app Tako.app").code, 0)
        XCTAssertNil(version("Tako.app.new"), "half a copy isn't left behind")
    }

    /// mv would put the app inside a folder that couldn't be cleared, and report success.
    func testAnOldCopyThatCannotBeRemovedStopsTheRename() throws {
        try app("Tako.app", says: "old")
        try app("Tako.app.new", says: "new")
        try app("Tako.app.previous", says: "older")
        try app("Tako.app.failed", says: "broken")
        XCTAssertEqual(try sh("rm() { return 1; }; if swap_app Tako.app; then exit 0; else exit 9; fi").code, 9)
        XCTAssertEqual(try sh("rm() { return 0; }; if restore_previous Tako.app; then exit 0; else exit 9; fi").code, 9)
        XCTAssertEqual(["Tako.app", "Tako.app.new", "Tako.app.previous", "Tako.app.failed"].map(version), ["old", "new", "older", "broken"])
        XCTAssertNil(version("Tako.app.previous/Tako.app"))
        XCTAssertNil(version("Tako.app.failed/Tako.app"))
    }

    func testQuittingAsksTakoAndPassesOnARefusal() throws {
        let ht = folder.appendingPathComponent("ht")
        func answer(_ script: String) throws {
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: ht)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ht.path)
        }
        let quit = "CODE=0; quit_tako ./ht quit || CODE=$?; exit $CODE"
        try answer("[ \"$1\" = quit ] && echo quitting")
        XCTAssertEqual(try sh(quit).code, 0)
        try answer("echo 'ht: @api is in the middle of something, so Tako stays open' >&2; exit 1")
        let refused = try sh(quit)
        XCTAssertEqual(refused.code, 75)
        XCTAssertEqual(refused.output, "@api is in the middle of something, so Tako stays open")
        try answer("echo 'ht: no answer' >&2; exit 1")
        XCTAssertEqual(try sh(quit).code, 1)
        // An older Tako doesn't know `quit`; macOS asks it instead. Never for real here.
        try answer("echo 'ht: malformed or oversized request' >&2; exit 1")
        XCTAssertEqual(try sh("osascript() { return 0; }; " + quit).code, 0)
        XCTAssertEqual(try sh("osascript() { return 1; }; " + quit).code, 1)
    }

    func testWaitingForAProcessGivesUp() throws {
        XCTAssertEqual(try sh("sleep 30 & P=$!; if wait_gone 1 $P; then C=0; else C=9; fi; kill $P; exit $C").code, 9)
        XCTAssertEqual(try sh("sleep 0.3 & wait_gone 5 $!").code, 0)
    }

    func testABuildIsStampedWithItsCommit() throws {
        let plist = folder.appendingPathComponent("Info.plist")
        let empty = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "2"], format: .xml, options: 0)
        try empty.write(to: plist)
        let repo = "git init -q r; git -C r -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one; "
        let stamped = try sh(repo + "\"$(dirname \"$0\")/stamp-build.sh\" Info.plist r; git -C r rev-parse --short=10 HEAD")
        XCTAssertEqual(stamped.code, 0, stamped.output)
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        XCTAssertEqual(info["TakoCommit"] as? String, stamped.output)
        XCTAssertEqual(info["TakoBuildNumber"] as? String, "1")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "1")
        XCTAssertNotNil(info["TakoBuildDate"])
    }
}
