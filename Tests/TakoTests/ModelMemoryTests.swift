import Foundation
import XCTest
@testable import Tako

final class ModelMemoryTests: XCTestCase {
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "tako-models-\(UUID().uuidString)"
        ModelMemory.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        ModelMemory.defaults.removePersistentDomain(forName: suite)
        ModelMemory.defaults = .standard
        super.tearDown()
    }

    func testEachProjectAndCLIRemembersItsOwnChoice() {
        let persistent = ModelChoice(model: "acme-3", effort: ReasoningEffort(rawValue: "persistent"))
        ModelMemory.remember(persistent, project: "/work/shop", kind: .codex)
        ModelMemory.remember(ModelChoice(model: "fable"), project: "/work/shop", kind: .claude)
        XCTAssertEqual(ModelMemory.choices(project: "/work/shop"), [.codex: persistent, .claude: ModelChoice(model: "fable")])
        XCTAssertEqual(ModelMemory.choices(project: "/work/other"), [:], "another project keeps the CLI's default")
        ModelMemory.remember(ModelChoice(), project: "/work/shop", kind: .codex)
        XCTAssertEqual(ModelMemory.choices(project: "/work/shop"), [.claude: ModelChoice(model: "fable")], "Default forgets it")
    }

    /// Quick Ask has no model menu: it starts on what was last picked for the folder's project.
    @MainActor func testAFolderStartsOnItsProjectsChoice() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(ModelMemory.choices(folder: folder.path), [:])
        ModelMemory.remember(ModelChoice(model: "opus", effort: .high), project: ModelMemory.project(of: folder.path), kind: .claude)
        let store = SessionStore(previewSessions: [], previewLayout: .grid)
        func options(_ kind: SessionKind) -> AgentOptions? {
            store.dispatchSpecs("fix it", kinds: [kind], cwd: folder.path, options: AgentOptions(mode: .plan),
                                models: ModelMemory.choices(folder: folder.path)).first?.options
        }
        XCTAssertEqual(options(.claude), AgentOptions(mode: .plan, model: "opus", effort: .high))
        XCTAssertEqual(options(.codex), AgentOptions(mode: .plan), "another CLI keeps its default")
    }

    @MainActor func testAPickBelongsToItsCLIAndIsWhatStarts() {
        let picker = ModelPicker(store: ModelCatalogStore { ModelCatalog(kind: $0.kind) })
        picker.chooseModel("fable", for: .claude)
        XCTAssertEqual(picker.choice(.claude), ModelChoice(model: "fable"))
        XCTAssertTrue(picker.choice(.codex).isDefault)
        XCTAssertEqual(picker.summary(.claude), "Fable")
        XCTAssertEqual(picker.summary(.codex), "Default")

        let store = SessionStore(previewSessions: [], previewLayout: .grid)
        let models: [SessionKind: ModelChoice] = [.claude: ModelChoice(model: "fable", effort: .high), .codex: ModelChoice()]
        let specs = store.dispatchSpecs("fix it", kinds: [.claude, .codex], cwd: "/tmp", options: AgentOptions(mode: .plan), models: models)
        XCTAssertEqual(specs.map(\.options), [AgentOptions(mode: .plan, model: "fable", effort: .high), AgentOptions(mode: .plan)])
        XCTAssertEqual(store.dispatchSpecs("fix it", kinds: [.codex], cwd: "/tmp", options: nil, models: models).map(\.options), [nil],
                       "with nothing picked the CLI's own default is left alone")
    }
}
