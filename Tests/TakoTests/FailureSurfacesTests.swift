import XCTest
@testable import Tako

/// Failures shown rather than dropped: the structured error, an approval that expired, launches
/// held back with a reason, and the first-run checklist.
final class FailureSurfacesTests: XCTestCase {
    func testAnErrorKeepsItsHeadlineAndDetailApart() {
        let error = UserFacingError(headline: "Worktree not created.", detail: "Not a git repository. Started in ~/x instead.")
        XCTAssertEqual(error.headline, "Worktree not created.")
        XCTAssertEqual(error.text, "Worktree not created. Not a git repository. Started in ~/x instead.")
        XCTAssertEqual(UserFacingError(headline: "Couldn't save the tile layout.").text, "Couldn't save the tile layout.")
    }

    func testAnExpiredRequestStaysUntilTheAgentStopsWaiting() {
        let at = Date(timeIntervalSinceReferenceDate: 0)
        var expired = ExpiredRequest.reduce(nil, .expired(summary: "Bash: rm -rf build", at: at))
        XCTAssertEqual(expired, ExpiredRequest(summary: "Bash: rm -rf build", at: at))
        expired = ExpiredRequest.reduce(expired, .stateChanged(needsAttention: true))
        XCTAssertNotNil(expired, "still waiting on its own prompt")
        XCTAssertNil(ExpiredRequest.reduce(expired, .stateChanged(needsAttention: false)), "answered in the terminal")
        XCTAssertNil(ExpiredRequest.reduce(expired, .held), "a new request replaces it")
        XCTAssertNil(ExpiredRequest.reduce(expired, .answered))
        XCTAssertNil(ExpiredRequest.reduce(nil, .stateChanged(needsAttention: true)))
    }

    func testALaunchIsHeldBackOnlyForWhatTakoCanSee() {
        XCTAssertEqual(LaunchBlock.check(kind: .codex, installed: false, accountName: "Default", isDefaultAccount: true, signedIn: true),
                       .notInstalled(.codex))
        XCTAssertEqual(LaunchBlock.check(kind: .claude, installed: true, accountName: "Work", isDefaultAccount: false, signedIn: false),
                       .signedOut(.claude, account: "Work"))
        // Not seeing a sign-in warns but never stops a launch (API keys, Bedrock, the Keychain).
        XCTAssertFalse(LaunchBlock.signedOut(.claude, account: "Work").preventsLaunch)
        XCTAssertTrue(LaunchBlock.notInstalled(.codex).preventsLaunch)
        // The default account may use a key Tako can't read; agy never says.
        XCTAssertNil(LaunchBlock.check(kind: .claude, installed: true, accountName: "Default", isDefaultAccount: true, signedIn: false))
        XCTAssertNil(LaunchBlock.check(kind: .agy, installed: true, accountName: "Work", isDefaultAccount: false, signedIn: false))
        XCTAssertNil(LaunchBlock.check(kind: .shell, installed: false, accountName: "Default", isDefaultAccount: true, signedIn: false))
        XCTAssertEqual(LaunchBlock.notInstalled(.codex).actionTitle, "How to Install")
        XCTAssertEqual(LaunchBlock.signedOut(.codex, account: "Work").actionTitle, "Sign In")
    }

    func testQuickAskNeedsTheAgentAndAFolder() {
        XCTAssertEqual(LaunchBlock.quickAsk(kind: .codex, installed: false, hasFolder: true), .notInstalled(.codex))
        XCTAssertEqual(LaunchBlock.quickAsk(kind: .claude, installed: true, hasFolder: false), .noFolderYet)
        XCTAssertEqual(LaunchBlock.noFolderYet.actionTitle, "New Agent…")
        XCTAssertNil(LaunchBlock.quickAsk(kind: .claude, installed: true, hasFolder: true))
    }

    func testTheChecklistWalksInstallSignInStart() {
        let looking = FirstRun.steps(.init(installed: nil, signedIn: [], agentStarted: false))
        XCTAssertEqual(looking.map(\.done), [false, false, false])

        let nothing = FirstRun.steps(.init(installed: [], signedIn: [], agentStarted: false))
        XCTAssertEqual(nothing.map(\.id), [.install, .signIn, .start])
        XCTAssertEqual(nothing.map(\.done), [false, false, false])

        let installed = FirstRun.steps(.init(installed: [.codex], signedIn: [], agentStarted: false))
        XCTAssertEqual(installed.map(\.done), [true, false, false])
        XCTAssertEqual(installed[0].detail, "Codex found.")

        let signedIn = FirstRun.steps(.init(installed: [.codex], signedIn: [.codex], agentStarted: false))
        XCTAssertEqual(signedIn.map(\.done), [true, true, false])
        XCTAssertFalse(FirstRun.isComplete(.init(installed: [.codex], signedIn: [.codex], agentStarted: false)))

        // agy can't say whether it is signed in, so it doesn't hold the list up.
        XCTAssertEqual(FirstRun.steps(.init(installed: [.agy], signedIn: [], agentStarted: false)).map(\.done), [true, true, false])

        let started = FirstRun.Facts(installed: [], signedIn: [], agentStarted: true)
        XCTAssertEqual(FirstRun.steps(started).map(\.done), [true, true, true])
        XCTAssertTrue(FirstRun.isComplete(started))
    }

    func testAnUpgradeSkipsTheChecklist() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "tako.firstrun.\(UUID().uuidString)"))
        FirstRun.settle(existingInstall: false, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: FirstRun.startedKey))
        FirstRun.noteAgentStarted(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: FirstRun.startedKey))

        let upgraded = try XCTUnwrap(UserDefaults(suiteName: "tako.firstrun.\(UUID().uuidString)"))
        FirstRun.settle(existingInstall: true, defaults: upgraded)
        XCTAssertTrue(upgraded.bool(forKey: FirstRun.startedKey))
    }
}
