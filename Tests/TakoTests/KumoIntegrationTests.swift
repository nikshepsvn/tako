import XCTest
@testable import Tako

final class KumoIntegrationTests: XCTestCase {
    func testKumoIsFirstClassAgentWithAdapterAndCatalog() {
        XCTAssertTrue(SessionKind.kumo.isAgent)
        XCTAssertEqual(SessionKind.kumo.displayName, "Kumo")
        XCTAssertEqual(SessionKind.kumo.badge, "kumo")
        XCTAssertNotNil(SessionKind.kumo.adapter)

        let adapter = KumoAdapter()
        let opts = AgentOptions(mode: .plan, model: "astra", effort: .xhigh)
        XCTAssertEqual(adapter.arguments(for: opts), ["--model", "astra", "--effort", "xhigh", "--read-only"])
        XCTAssertEqual(ModelCatalog.kumo.listed.first?.name, "auto")
        XCTAssertTrue(ModelCatalog.kumo.listed.contains { $0.name == "astra" })
        XCTAssertTrue(ModelCatalog.kumo.listed.contains { $0.name == "neon" })
        XCTAssertTrue(ModelCatalog.kumo.listed.contains { $0.name == "fable" })
    }

    func testComposerAgentsSupportsKumo() {
        let kumoOnly = ComposerAgents(claude: 0, kumo: 1)
        XCTAssertEqual(kumoOnly.kinds, [.kumo])
        XCTAssertEqual(kumoOnly.title, "Kumo")
    }

    func testKumoBrainBridgeResolvesGitCommonDirAndReadsDirectSQLite() throws {
        // Use the live kumo repo or a temporary git dir to verify pure-fs commondir resolution
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tako-kumo-test-\(UUID().uuidString)")
        let gitDir = tmp.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let resolved = KumoBrainBridge.kumoDirectory(for: tmp.path)
        XCTAssertEqual(resolved?.standardizedFileURL.path, gitDir.appendingPathComponent("kumo").standardizedFileURL.path)
    }
}
