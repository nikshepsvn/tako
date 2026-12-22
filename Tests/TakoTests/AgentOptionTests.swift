import Foundation
import XCTest
@testable import Tako

final class AgentOptionTests: XCTestCase {
    func testEmptyOptionsAddNoFlags() {
        XCTAssertEqual(AgentOptions().arguments(for: .claude), [])
        XCTAssertEqual(AgentOptions().arguments(for: .codex), [])
        XCTAssertTrue(AgentOptions().isEmpty)
    }

    func testClaudeModesUseItsPermissionModes() {
        let expected: [PermissionMode: String] = [.supervised: "default", .acceptEdits: "acceptEdits",
                                                  .plan: "plan", .fullAccess: "bypassPermissions"]
        for (mode, value) in expected {
            XCTAssertEqual(AgentOptions(mode: mode).arguments(for: .claude), ["--permission-mode", value])
        }
    }

    func testCodexModesUseApprovalAndSandboxFlags() {
        XCTAssertEqual(AgentOptions(mode: .acceptEdits).arguments(for: .codex),
                       ["--ask-for-approval", "on-request", "--sandbox", "workspace-write"])
        XCTAssertEqual(AgentOptions(mode: .plan).arguments(for: .codex),
                       ["--ask-for-approval", "on-request", "--sandbox", "read-only"])
        XCTAssertEqual(AgentOptions(mode: .fullAccess).arguments(for: .codex), ["--dangerously-bypass-approvals-and-sandbox"])
    }

    func testModelAndEffort() {
        XCTAssertEqual(AgentOptions(model: "opus").arguments(for: .claude), ["--model", "opus"])
        XCTAssertEqual(AgentOptions(model: "gpt-5-codex", effort: .high).arguments(for: .codex),
                       ["-m", "gpt-5-codex", "-c", "model_reasoning_effort=\"high\""])
        XCTAssertEqual(AgentOptions(model: "fable", effort: .xhigh).arguments(for: .claude), ["--model", "fable", "--effort", "xhigh"])
        XCTAssertEqual(AgentOptions(effort: ReasoningEffort(rawValue: "persistent")).arguments(for: .codex),
                       ["-c", "model_reasoning_effort=\"persistent\""])
        XCTAssertEqual(AgentOptions(model: "nova-1-high").arguments(for: .agy), ["--model", "nova-1-high"])
    }

    func testAnEffortThatCouldBreakTheShellIsDropped() {
        for level in ["high\" -c x=\"1", "$(whoami)", "", "High Effort"] {
            for kind in [SessionKind.claude, .codex, .agy] {
                XCTAssertEqual(AgentOptions(effort: ReasoningEffort(rawValue: level)).arguments(for: kind), [], "\(level)")
            }
        }
    }

    func testModelNamesThatCouldBreakTheShellAreDropped() {
        XCTAssertNil(AgentOptions.validModel("opus; rm -rf ~"))
        XCTAssertNil(AgentOptions.validModel("$(whoami)"))
        XCTAssertNil(AgentOptions.validModel(""))
        XCTAssertEqual(AgentOptions.validModel(" opus[1m] "), "opus[1m]")
        XCTAssertEqual(AgentOptions(model: "a b").arguments(for: .claude), [])
    }

    func testSummary() {
        XCTAssertEqual(AgentOptions(mode: .plan, model: "opus").summary, "Opus · Plan")
        XCTAssertEqual(AgentOptions(model: "claude-opus-4-6", effort: .xhigh).summary, "claude-opus-4-6 · Extra High effort")
        XCTAssertNil(AgentOptions().summary)
    }

    func testRoundTripsThroughJSON() throws {
        let options = AgentOptions(mode: .acceptEdits, model: "sonnet", effort: .low)
        XCTAssertEqual(try JSONDecoder().decode(AgentOptions.self, from: JSONEncoder().encode(options)), options)
    }

    func testOldSavedOptionsLoadAndAnUnknownLevelSurvives() throws {
        let old = try JSONDecoder().decode(AgentOptions.self, from: Data(#"{"mode":"plan","effort":"high"}"#.utf8))
        XCTAssertEqual(old, AgentOptions(mode: .plan, effort: .high))
        for json in [#"{"effortLevel":"galactic"}"#, #"{"effort":"galactic"}"#] {
            let unknown = try JSONDecoder().decode(AgentOptions.self, from: Data(json.utf8))
            XCTAssertEqual(unknown.effort?.rawValue, "galactic")
            XCTAssertEqual(try JSONDecoder().decode(AgentOptions.self, from: JSONEncoder().encode(unknown)), unknown)
        }
    }

    /// An older Tako read `effort` as one of three words and lost the whole session on any other.
    func testANewLevelIsKeptWhereAnOlderTakoDoesNotTripOnIt() throws {
        func keys(_ options: AgentOptions) throws -> Set<String> {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as? [String: Any]
            return Set(json?.keys.map { $0 } ?? [])
        }
        XCTAssertEqual(try keys(AgentOptions(effort: .medium)), ["effort"])
        XCTAssertEqual(try keys(AgentOptions(effort: .xhigh)), ["effortLevel"])
    }
}
