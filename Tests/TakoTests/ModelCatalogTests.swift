import Foundation
import XCTest
@testable import Tako

final class ModelCatalogTests: XCTestCase {
    private let cache = Data(#"""
    {"fetched_at":"2030-01-01T00:00:00Z","models":[
      {"slug":"acme-2","display_name":"Acme Two","visibility":"list","priority":2,"default_reasoning_level":"low",
       "supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]},
      {"slug":"acme-3","display_name":"Acme Three","visibility":"list","priority":1,"default_reasoning_level":"medium",
       "supported_reasoning_levels":[{"effort":"medium"},{"effort":"persistent"}]},
      {"slug":"acme-hidden","display_name":"Hidden","visibility":"hide","priority":3,"supported_reasoning_levels":["high"]},
      {"slug":"acme; rm -rf ~","display_name":"Bad","visibility":"list","priority":0}
    ]}
    """#.utf8)

    func testCodexListsItsVisibleModelsInItsOwnOrderEachWithItsLevels() {
        let catalog = ModelCatalog.codex(cache: cache)
        XCTAssertNil(catalog.problem)
        XCTAssertEqual(catalog.listed.map(\.name), ["acme-3", "acme-2"])
        XCTAssertEqual(catalog.listed.map(\.title), ["Acme Three", "Acme Two"])
        XCTAssertEqual(catalog.efforts(for: "acme-3").map(\.rawValue), ["medium", "persistent"])
        XCTAssertEqual(catalog.efforts(for: "acme-hidden"), [.high], "a hidden model typed by name still has its levels")
        XCTAssertEqual(catalog.efforts(for: "typed-by-hand"), [], "levels Tako can't know aren't made up")
    }

    func testAListThatCannotBeReadSaysSoAndIsEmpty() {
        for catalog in [ModelCatalog.codex(cache: nil), .codex(cache: Data("{".utf8)), .codex(cache: Data(#"{"models":[]}"#.utf8)),
                        .agy(output: nil), .agy(output: "Fetching available models...\n")] {
            XCTAssertNotNil(catalog.problem)
            XCTAssertTrue(catalog.listed.isEmpty)
        }
    }

    func testAgyListsNamesAndTitles() {
        let catalog = ModelCatalog.agy(output: "Fetching available models...\nnova-1-high\tNova (High)\nnova-1-low\tNova (Low)\n")
        XCTAssertNil(catalog.problem)
        XCTAssertEqual(catalog.listed.map(\.name), ["nova-1-high", "nova-1-low"])
        XCTAssertEqual(catalog.title("nova-1-low"), "Nova (Low)")
        XCTAssertEqual(catalog.efforts(for: "nova-1-high"), [], "its effort is part of the name")
    }

    func testClaudeOffersFableFirstAndTheLevelsOfEachModel() {
        XCTAssertEqual(ModelCatalog.claude.listed.map(\.name), ["fable", "opus", "sonnet", "haiku"])
        XCTAssertEqual(ClaudeModels.efforts(for: "opus").map(\.rawValue), ["low", "medium", "high", "xhigh", "max"])
        XCTAssertEqual(ClaudeModels.efforts(for: "opus[1m]"), ClaudeModels.allEfforts)
        XCTAssertEqual(ClaudeModels.efforts(for: "claude-opus-4-6"), [.low, .medium, .high, .max])
        XCTAssertEqual(ClaudeModels.efforts(for: "claude-opus-4-7"), ClaudeModels.allEfforts)
        XCTAssertEqual(ClaudeModels.efforts(for: "claude-opus-4-20250514"), [], "a date isn't a minor version")
        XCTAssertEqual(ClaudeModels.efforts(for: "claude-haiku-4-5-20251001"), [])
        XCTAssertEqual(ClaudeModels.efforts(for: "claude-sonnet-5"), ClaudeModels.allEfforts)
        XCTAssertEqual(ClaudeModels.efforts(for: "someone-elses-model"), [])
    }

    func testAnotherModelKeepsTheEffortOnlyWhereItTakesIt() {
        let catalog = ModelCatalog.codex(cache: cache)
        let high = ModelChoice(model: "acme-2", effort: .high)
        XCTAssertEqual(catalog.moving(high, to: "acme-3"), ModelChoice(model: "acme-3"))
        XCTAssertEqual(catalog.moving(high, to: "acme-hidden"), ModelChoice(model: "acme-hidden", effort: .high))
    }

    func testACloudBoxHasItsOwnList() {
        XCTAssertTrue(ModelCatalog.cloud(.codex).listed.isEmpty)
        XCTAssertNotNil(ModelCatalog.cloud(.codex).problem)
        XCTAssertEqual(ModelCatalog.cloud(.claude), .claude)
    }

    @MainActor func testAListIsReadOnceAndAFailedOneIsAskedForAgain() async {
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads()
        let store = ModelCatalogStore { account in
            reads.count += 1
            return ModelCatalog(kind: account.kind, models: reads.count > 1 ? [.init(name: "nova", title: "Nova")] : [],
                                problem: reads.count > 1 ? nil : "no answer")
        }
        let account = AgentAccount(id: AgentAccount.defaultID, kind: .agy, name: "Default")
        let first = await store.catalog(for: account)
        XCTAssertEqual(first.problem, "no answer")
        let second = await store.catalog(for: account)
        XCTAssertEqual(second.listed.map(\.name), ["nova"])
        _ = await store.catalog(for: account)
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(store.title("nova", kind: .agy), "Nova")
        XCTAssertNil(store.title("nova", kind: .codex))
    }

    // MARK: - What Default stands for

    func testCodexDefaultComesFromTheTopOfItsConfig() {
        let catalog = ModelCatalog.codex(cache: cache)
        let config = "model = \"acme-3\" # the big one\nmodel_reasoning_effort = 'persistent'\n[profiles.fast]\nmodel = \"acme-2\"\n"
        let known = CLIDefault.codex(config: config)
        XCTAssertEqual(known, CLIDefault(model: "acme-3", effort: ReasoningEffort(rawValue: "persistent"), isKnown: true))
        XCTAssertEqual(known.modelTitle(in: catalog), "Acme Three")
        XCTAssertEqual(known.effort(on: nil, in: catalog)?.rawValue, "persistent")
        XCTAssertNil(known.effort(on: "acme-2", in: catalog), "a level that model doesn't take isn't claimed")
        XCTAssertEqual(CLIDefault.codex(config: "model = \"acme-3\"").effort(on: "acme-2", in: catalog), .low, "the model's own")
        XCTAssertNil(CLIDefault.codex(config: "").modelTitle(in: catalog))
        XCTAssertFalse(CLIDefault.codex(config: "profile = \"fast\"\nmodel = \"acme-3\"").isKnown)
    }

    func testAProjectsOwnSettingsMakeTheDefaultUnknown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (home, project) = (root.appendingPathComponent("home/.claude"), root.appendingPathComponent("work/shop"))
        let inside = project.appendingPathComponent("src")
        for folder in [home, inside, project.appendingPathComponent(".claude")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data(#"{"model":"opus"}"#.utf8).write(to: home.appendingPathComponent("settings.json"))
        let managed = root.appendingPathComponent("none")
        func read(_ environment: [String: String] = [:]) -> CLIDefault {
            CLIDefault.read(.claude, home: home, folder: inside.path, environment: environment, managed: managed)
        }
        XCTAssertEqual(read().modelTitle(in: .claude), "Opus")
        XCTAssertFalse(read(["ANTHROPIC_MODEL": "haiku"]).isKnown)
        try Data(#"{"model":"haiku"}"#.utf8).write(to: project.appendingPathComponent(".claude/settings.json"))
        XCTAssertFalse(read().isKnown)
    }
}
