import XCTest
@testable import Tako

final class AccountTests: XCTestCase {
    func testDefaultAccountNeverOverridesTheCLIRoot() {
        // Setting CLAUDE_CONFIG_DIR=~/.claude would create a second, separate Keychain sign-in.
        XCTAssertEqual(AgentAccount(id: "default", kind: .claude, name: "Default").environment, [:])
        XCTAssertEqual(AgentAccount(id: "default", kind: .codex, name: "Default").environment, [:])
    }

    func testExtraAccountsRunFromTheirOwnRoot() {
        let codex = AgentAccount(id: "work", kind: .codex, name: "Work")
        XCTAssertEqual(codex.environment["CODEX_HOME"], AccountStore.root.appendingPathComponent("codex/work").path)
        let claude = AgentAccount(id: "work", kind: .claude, name: "Work")
        XCTAssertEqual(claude.environment["CLAUDE_CONFIG_DIR"], AccountStore.root.appendingPathComponent("claude/work").path)
    }
}
