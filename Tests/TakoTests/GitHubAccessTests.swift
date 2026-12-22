import Foundation
import XCTest
@testable import Tako

/// A project only signed-in people can read: found out before a box is started, and asked then.
final class GitHubAccessTests: XCTestCase {
    // MARK: - The look

    func testWhatGitSaysTellsAPrivateProjectFromNoAnswer() {
        func read(_ errors: String, timedOut: Bool = false) -> GitHubAccess.Look { GitHubAccess.read(succeeded: false, timedOut: timedOut, errors: errors) }
        XCTAssertEqual(GitHubAccess.read(succeeded: true, timedOut: false, errors: ""), .open)
        XCTAssertEqual(read("fatal: could not read Username for 'https://github.com': terminal prompts disabled\n"), .needsSignIn)
        XCTAssertEqual(read("remote: Repository not found.\nfatal: repository 'https://github.com/a/b.git/' not found\n"), .needsSignIn)
        XCTAssertEqual(read("fatal: unable to access 'https://github.com/a/b.git/': Could not resolve host: github.com\n"), .unknown)
        XCTAssertEqual(read("", timedOut: true), .unknown)
    }

    func testTheLookAsksWithoutASignInAndGivesUpInTime() throws {
        let asks = try OneAnswerServer("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(GitHubAccess.look("http://127.0.0.1:\(asks.port)/me/web.git", seconds: 20), .needsSignIn)
        XCTAssertTrue(asks.heard.contains("GET /me/web.git/info/refs"), asks.heard)
        XCTAssertFalse(asks.heard.lowercased().contains("authorization:"), asks.heard)

        let silent = try OneAnswerServer(nil)
        let begun = Date()
        XCTAssertEqual(GitHubAccess.look("http://127.0.0.1:\(silent.port)/me/web.git", seconds: 0.5), .unknown)
        XCTAssertTrue(Date().timeIntervalSince(begun) < 10)
    }

    func testSettingsNameTheProjectsThatNeedIt() {
        XCTAssertNil(GitHubAccess.settingsNote([]))
        XCTAssertEqual(GitHubAccess.settingsNote(["web"]), "web is private on GitHub, so its box can't copy it until this is on.")
        XCTAssertEqual(GitHubAccess.settingsNote(["api", "web"]), "api, web are private on GitHub, so their boxes can't copy them until this is on.")
    }

    // MARK: - The question

    @MainActor private final class Fixture {
        let consent = GitHubConsent()
        var shared = false, looks = 0, questions: [String] = [], notes: [String] = []
        var answers: [CheckedContinuation<Bool, Never>] = []

        init(_ look: GitHubAccess.Look, hasSignIn: Bool = true) {
            consent.look = { [weak self] _ in
                await self?.looked()
                return look
            }
            consent.hasSignIn = { hasSignIn }
            consent.isShared = { [weak self] in self?.shared ?? false }
            consent.share = { [weak self] in self?.shared = true }
        }

        func start(_ agent: String = "1", _ project: String = "web", isThere: Bool = true) -> Task<String?, Never> {
            let ask: GitHubConsent.Ask = { [weak self] title, text in
                self?.questions.append(title + "\n" + text)
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { self?.answers.append($0) }
                } onCancel: { Task { @MainActor in self?.answer(false) } }
            }
            return Task {
                do {
                    try await consent.settle(project, url: "https://github.com/me/\(project).git", agent: agent, ask: isThere ? ask : nil) { notes.append($0) }
                    return nil
                } catch { return "\(error)" }
            }
        }

        private func looked() { looks += 1 }
        func answer(_ isYes: Bool) { if !answers.isEmpty { answers.removeFirst().resume(returning: isYes) } }
        func untilAsked(_ count: Int = 1) async { for _ in 0..<500 where questions.count < count { try? await Task.sleep(nanoseconds: 5_000_000) } }
    }

    @MainActor
    func testAYesTurnsTheSettingOnAndTheSameStartGoesOn() async {
        let made = Fixture(.needsSignIn)
        let one = made.start("1"), two = made.start("2")
        await made.untilAsked()
        XCTAssertFalse(made.shared, "never on by itself")
        XCTAssertTrue(made.questions[0].contains("the token gh uses on this Mac") && made.questions[0].contains("Any code that runs on a box can use it"), made.questions[0])
        made.answer(true)
        let ends = [await one.value, await two.value]
        XCTAssertEqual(ends, [nil, nil])
        XCTAssertTrue(made.shared)
        XCTAssertEqual(made.questions.count, 1, "agents started together share it")
        XCTAssertEqual(made.notes.count, 1)
        let looks = made.looks
        _ = await made.start("3").value
        XCTAssertEqual(made.looks, looks, "with the setting on there is nothing to find out")
    }

    @MainActor
    func testANoEndsTheStartWithTheReasonAndTheNextTryAsksAgain() async {
        let made = Fixture(.needsSignIn)
        let one = made.start()
        await made.untilAsked()
        made.answer(false)
        let why = await one.value
        XCTAssertEqual(why?.contains("No box was started"), true)
        XCTAssertEqual(why?.contains(CloudSettings.githubTitle), true)
        XCTAssertFalse(made.shared)
        let again = made.start()
        await made.untilAsked(2)
        made.answer(true)
        let end = await again.value
        XCTAssertNil(end)
    }

    /// Phone Mode, or a helper nobody is watching.
    @MainActor
    func testNobodyThereIsNoQuestionAndNoYes() async {
        let made = Fixture(.needsSignIn)
        let why = await made.start(isThere: false).value
        XCTAssertEqual(why?.contains("No box was started"), true)
        XCTAssertTrue(made.questions.isEmpty && !made.shared)
    }

    @MainActor
    func testAnOpenProjectOrNoAnswerGoesOnUnasked() async {
        for look in [GitHubAccess.Look.open, .unknown] {
            let made = Fixture(look)
            let ends = [await made.start().value, await made.start(isThere: false).value]
            XCTAssertEqual(ends, [nil, nil])
            XCTAssertTrue(made.questions.isEmpty && !made.shared)
            XCTAssertEqual(made.looks, look == .open ? 1 : 2, "an open one is looked at once")
        }
    }

    @MainActor
    func testWithoutASignInOnThisMacThereIsNothingToAsk() async {
        let made = Fixture(.needsSignIn, hasSignIn: false)
        let why = await made.start().value
        XCTAssertEqual(why?.contains("gh auth login"), true)
        XCTAssertTrue(made.questions.isEmpty)
    }

    @MainActor
    func testAMoveStoppedDuringTheLookIsNotAskedAbout() async {
        let made = Fixture(.needsSignIn)
        made.consent.look = { _ in
            while !Task.isCancelled { await Task.yield() }
            return .needsSignIn
        }
        let start = made.start()
        start.cancel()
        let why = await start.value
        XCTAssertNotNil(why)
        XCTAssertTrue(made.questions.isEmpty)
    }

    @MainActor
    func testTheQuestionGoesWhenTheLastPaneThatWaitsIsClosed() async {
        let made = Fixture(.needsSignIn)
        let one = made.start("1"), two = made.start("2")
        await made.untilAsked()
        try? await Task.sleep(nanoseconds: 50_000_000)
        made.consent.closed("1")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(made.answers.count, 1, "the other still waits for it")
        made.consent.closed("2")
        let ends = [await one.value, await two.value]
        XCTAssertTrue(ends.allSatisfy { $0 != nil } && !made.shared, "closing is no yes")
    }
}

/// Answers each request with the same bytes, or never. On this Mac only.
private final class OneAnswerServer: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: Int32
    private let lock = NSLock()
    private var said = ""
    var heard: String { lock.withLock { said } }

    init(_ answer: String?) throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isUp = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &size) == 0 }
        }
        guard isUp else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        guard let answer else { return }
        Thread.detachNewThread { [self, listener] in
            while true {
                let peer = accept(listener, nil, nil)
                guard peer >= 0 else { return }
                var bytes = [UInt8](repeating: 0, count: 8192)
                let count = read(peer, &bytes, bytes.count)
                lock.withLock { said += String(decoding: bytes.prefix(max(0, count)), as: UTF8.self) }
                _ = answer.withCString { write(peer, $0, strlen($0)) }
                close(peer)
            }
        }
    }

    deinit { close(listener) }
}
