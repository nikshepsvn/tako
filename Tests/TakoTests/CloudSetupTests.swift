import AppKit
import XCTest
@testable import Tako

/// Settings › Cloud: what each line says, and what its buttons do. Secrets live in a
/// `MemorySecretStore`, boat is a closure, and the SSH key is made in a temporary folder.
@MainActor
final class CloudSetupTests: XCTestCase {
    nonisolated(unsafe) private var folder: URL!
    nonisolated(unsafe) private var secrets: MemorySecretStore!
    nonisolated(unsafe) private var savedDefaults: [String: Any] = [:]
    nonisolated private let defaultsKeys = [CloudSettings.dailyKey, CloudSettings.idleKey, CloudSettings.silentKey]
    private let boatKey = "boat_test0123456789"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-setup-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        secrets = MemorySecretStore()
        Vault.use(secrets)
        for key in defaultsKeys { savedDefaults[key] = UserDefaults.standard.object(forKey: key); UserDefaults.standard.removeObject(forKey: key) }
    }

    override func tearDown() {
        Vault.use(MemorySecretStore())
        try? FileManager.default.removeItem(at: folder)
        for key in defaultsKeys { UserDefaults.standard.set(savedDefaults[key], forKey: key) }
        super.tearDown()
    }

    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var _keys: [String] = []
        var keys: [String] { lock.withLock { _keys } }
        func add(_ key: String) { lock.withLock { _keys.append(key) } }
    }

    private var sshKey: BoxSSHKey { BoxSSHKey(path: folder.appendingPathComponent("ssh/key").path) }

    private func make(asked: Asked = Asked(),
                      answer: @escaping @Sendable () throws -> BoatProvider.KeyCheck = { BoatProvider.KeyCheck(canStart: true) })
        -> (setup: CloudSetup, availability: CloudAvailability) {
        let ssh = sshKey, now = now
        let availability = CloudAvailability(lookup: { Vault.hasBoatKey() }, sshKey: { ssh.state == .ready })
        let setup = CloudSetup(availability: availability, sshKey: ssh, directory: folder, now: { now },
                               checkKey: { key in asked.add(key); return try answer() })
        return (setup, availability)
    }

    private func write(_ name: String, _ text: String) throws {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    // MARK: - Lines

    func testEachLineSaysWhetherItIsThere() {
        var facts = CloudSetupFacts()
        XCTAssertEqual(CloudSetupRow.row(.claude, facts).state, CloudSettings.usesClaudeToken ? .optional : .onBox)
        facts.usesClaudeToken = true
        func state(_ item: CloudSetupRow.Item) -> CloudSetupRow.State { CloudSetupRow.row(item, facts).state }
        XCTAssertEqual(state(.boatKey), .missing)
        XCTAssertEqual(state(.sshKey), .missing)
        XCTAssertEqual(state(.claude), .optional, "a box starts without it")
        XCTAssertFalse(facts.isReady)
        facts.hasBoatKey = true
        XCTAssertEqual(state(.boatKey), .done)
        XCTAssertFalse(facts.isReady, "no way to reach a box yet")
        for half in [BoxSSHKey.State.noPublicKey, .noPrivateKey] {
            facts.sshKey = half
            XCTAssertEqual(state(.sshKey), .missing)
            XCTAssertFalse(facts.isReady)
        }
        facts.sshKey = .ready
        XCTAssertEqual(state(.sshKey), .done)
        XCTAssertTrue(facts.isReady, "a Claude token isn't needed")
        facts.hasClaudeToken = true
        XCTAssertEqual(state(.claude), .done)
        XCTAssertEqual(state(.agy), .onBox)
        XCTAssertEqual(state(.codex), .onBox, "nothing goes before the user agreed")
        facts.sharesCodex = true
        XCTAssertEqual(state(.codex), .done)
    }

    // MARK: - boat key

    func testAKeyIsSavedOnceBoatTakesItAndCloudOpens() async throws {
        try write("ssh/key", "private")
        try write("ssh/key.pub", "ssh-ed25519 AAAA tako")
        let asked = Asked()
        let (setup, availability) = make(asked: asked)
        await setup.refresh()
        XCTAssertTrue(availability.isKnown)
        XCTAssertFalse(availability.isReady)
        XCTAssertNil(Vault.boatAPIKey())
        let saved = await setup.saveBoatKey(" \(boatKey)\n")
        XCTAssertTrue(saved)
        XCTAssertEqual(asked.keys, [boatKey])
        XCTAssertEqual(setup.row(.boatKey).state, .done)
        XCTAssertTrue(availability.hasKey)
        XCTAssertTrue(availability.isReady)
        XCTAssertEqual(Vault.boatAPIKey(), boatKey, "the running app uses it at once")

        await setup.remove(.boatKey)
        XCTAssertEqual(setup.row(.boatKey).state, .missing)
        XCTAssertFalse(availability.hasKey)
        XCTAssertFalse(availability.isReady)
        XCTAssertNil(Vault.boatAPIKey(), "a removed key isn't used from memory")
        XCTAssertFalse(secrets.has(Vault.boatService))
    }

    func testARefusedKeyIsNotSavedAndBoatsAnswerIsShownWithoutTheKey() async {
        let key = boatKey
        let (setup, availability) = make(answer: { throw BoxError.unauthorized("key \(key) has expired") })
        let saved = await setup.saveBoatKey(boatKey)
        XCTAssertFalse(saved)
        XCTAssertFalse(secrets.has(Vault.boatService))
        XCTAssertFalse(availability.hasKey)
        XCTAssertEqual(setup.notices[.boatKey], .failed("Not saved. boat refused the API key: key … has expired"))
    }

    func testWhatIsNoBoatKeyIsNeverSent() async {
        let asked = Asked()
        let (setup, _) = make(asked: asked)
        for text in ["", "boat_a b", "boat_a\nX-Header: 1", "sk-ant-oat01-secret", "boat_$(id)"] {
            let saved = await setup.saveBoatKey(text)
            XCTAssertFalse(saved)
        }
        XCTAssertEqual(asked.keys, [])
        XCTAssertFalse(secrets.has(Vault.boatService))
    }

    func testAGoodKeyOnAnAccountThatCannotStartBoxesSaysSo() async {
        let (setup, _) = make(answer: { BoatProvider.KeyCheck(canStart: false, reason: "no plan") })
        let saved = await setup.saveBoatKey(boatKey)
        XCTAssertTrue(saved)
        guard case .warning(let text)? = setup.notices[.boatKey] else { return XCTFail("expected a warning") }
        XCTAssertTrue(text.contains("no plan"), text)
    }

    func testAKeychainThatSaysNoIsReported() async {
        let (setup, availability) = make()
        secrets.failNext(SecretStoreError("The Keychain didn't save it: locked"))
        let saved = await setup.saveBoatKey(boatKey)
        XCTAssertFalse(saved)
        XCTAssertEqual(setup.notices[.boatKey], .failed("The Keychain didn't save it: locked"))
        XCTAssertFalse(availability.hasKey)
        XCTAssertNil(Vault.boatAPIKey())
    }

    func testRemovingTheKeyWarnsWhileABoxRuns() async throws {
        let (setup, _) = make()
        await setup.refresh()
        XCTAssertFalse(setup.boatKeyRemovalWarning.contains("running"))
        var ledger = BoxLedger()
        ledger.open(box: "bx_abcd2345", project: "k", until: now.addingTimeInterval(1200), multiplier: 1, now: now.addingTimeInterval(-600))
        try JSONEncoder().encode(ledger).write(to: folder.appendingPathComponent(CloudFile.usage))
        await setup.refresh()
        XCTAssertTrue(setup.boatKeyRemovalWarning.hasPrefix("A box is running. Without the key Tako can't stop it"))
    }

    // MARK: - Secrets in memory

    func testTheVaultReadsTheKeychainOnceAndForgetsWhatChanged() throws {
        try secrets.save("boat_old", service: Vault.boatService)
        XCTAssertEqual(Vault.boatAPIKey(), "boat_old")
        XCTAssertEqual(Vault.boatAPIKey(), "boat_old")
        XCTAssertEqual(secrets.reads, 1)
        try Vault.save("boat_new", service: Vault.boatService)
        XCTAssertEqual(Vault.boatAPIKey(), "boat_new")
        XCTAssertEqual(secrets.reads, 1, "what was just typed isn't read back, which could ask the user")
        try Vault.remove(Vault.boatService)
        XCTAssertNil(Vault.boatAPIKey())
    }

    func testOnlyWholePlainTokensPass() {
        XCTAssertTrue(Vault.isPlainToken("sk-ant-oat01-aB_9"))
        for bad in ["", "a b", "a\n", "a\nb", "a'b", "$(id)"] { XCTAssertFalse(Vault.isPlainToken(bad), bad) }
    }

    // MARK: - SSH key

    func testTheSSHKeyIsMadeWhenMissingAndNeverReplaced() async throws {
        let (setup, _) = make()
        await setup.refresh()
        XCTAssertEqual(setup.row(.sshKey).state, .missing)
        await setup.makeSSHKey()
        XCTAssertNil(setup.notices[.sshKey])
        XCTAssertEqual(setup.row(.sshKey).state, .done)
        let made = try XCTUnwrap(sshKey.publicKey)
        XCTAssertTrue(made.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(made.hasSuffix(" tako"), "no user or host name goes to boat")
        let mode = try FileManager.default.attributesOfItem(atPath: sshKey.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("ssh").path).sorted(), ["key", "key.pub"])
        let secret = read("ssh/key")
        await setup.makeSSHKey()
        XCTAssertEqual(read("ssh/key"), secret)

        // The public half alone is written again, from the private one.
        try FileManager.default.removeItem(atPath: sshKey.path + ".pub")
        XCTAssertEqual(sshKey.state, .noPublicKey)
        XCTAssertNil(sshKey.publicKey)
        await setup.makeSSHKey()
        XCTAssertEqual(sshKey.publicKey?.split(separator: " ").prefix(2).joined(separator: " "),
                       made.split(separator: " ").prefix(2).joined(separator: " "))
        XCTAssertEqual(read("ssh/key"), secret)
    }

    func testAHalfKeyThatCannotBeCompletedIsLeftAlone() async throws {
        try write("ssh/key.pub", "ssh-ed25519 AAAA theirs")
        let (setup, availability) = make()
        await setup.makeSSHKey()
        guard case .failed(let text)? = setup.notices[.sshKey] else { return XCTFail("expected a failure") }
        XCTAssertTrue(text.contains("move it away"), text)
        XCTAssertEqual(read("ssh/key.pub"), "ssh-ed25519 AAAA theirs")
        XCTAssertNil(read("ssh/key"))
        XCTAssertNil(sshKey.publicKey, "no box is started that Tako couldn't sign in to")
        XCTAssertFalse(availability.isReady)
    }

    // MARK: - Claude

    func testTheClaudeTokenIsSavedPlainOrNotAtAll() async {
        let (setup, _) = make()
        await setup.refresh()
        var opened = 0
        setup.connectClaude { opened += 1 }
        XCTAssertEqual(opened, 1)
        XCTAssertTrue(setup.connectingClaude)
        for bad in ["", "sk-ant-oat01-x; rm -rf ~", "Store this token securely.", "sk-ant-api03-abc", "boat_abc"] {
            let saved = await setup.saveClaudeToken(bad)
            XCTAssertFalse(saved, bad)
            XCTAssertFalse(secrets.has(Vault.claudeTokenService), bad)
            guard case .failed? = setup.notices[.claude] else { return XCTFail("nothing said about \(bad)") }
        }
        XCTAssertTrue(setup.connectingClaude, "the field stays for another try")
        let saved = await setup.saveClaudeToken("sk-ant-oat01-abc_DEF")
        XCTAssertTrue(saved)
        XCTAssertFalse(setup.connectingClaude)
        XCTAssertEqual(setup.row(.claude).state, CloudSettings.usesClaudeToken ? .done : .onBox)
        XCTAssertEqual(Vault.claudeOAuthToken(), "sk-ant-oat01-abc_DEF")
        await setup.remove(.claude)
        XCTAssertEqual(setup.row(.claude).state, CloudSettings.usesClaudeToken ? .optional : .onBox)
        XCTAssertNil(Vault.claudeOAuthToken())
    }

    func testTheTokenCommandRunsWithoutTakosLaunchFlags() {
        XCTAssertTrue(ClaudeAdapter.wrapperScript().contains(#"[ "$1" = "setup-token" ] && exec claude "$@""#))
    }

    func testATokenANarrowPaneWrappedIsPutTogether() {
        let token = "sk-ant-oat01-" + String(repeating: "aB3_", count: 20)
        let first = token.prefix(40), second = token.dropFirst(40).prefix(40), rest = token.dropFirst(80)
        XCTAssertEqual(CloudSetup.unwrapped("\(first)\n\(second)\n\(rest)\n"), token)
        XCTAssertEqual(CloudSetup.unwrapped(token), token)
        let withText = "\(token)\n\nStore this token securely"
        XCTAssertFalse(Vault.isPlainToken(CloudSetup.unwrapped(withText)), "words copied along don't become part of it")
    }

    // MARK: - Limits

    func testLimitsSetHereAreTheOnesBoxesLiveBy() throws {
        XCTAssertEqual(BoxLimits.current, BoxLimits())
        CloudSettings.dailyDollars = try BoxLimitInput.parseDollars("$2.50", locale: Locale(identifier: "en_US")).get()
        CloudSettings.idleMinutes = try BoxLimitInput.parseIdleMinutes(" 45 ").get()
        XCTAssertEqual(BoxLimits.current, BoxLimits(idleMinutes: 45, silentMinutes: 60, dailyDollars: 2.5))
        XCTAssertEqual(try BoxLimitInput.parseDollars("1,5", locale: Locale(identifier: "de_DE")).get(), 1.5)
    }

    func testBadLimitsAreRefused() {
        for text in ["", "0", "-1", "abc", "1.2.3", "1e3", "inf", "nan", "100", "1,5"] {
            XCTAssertThrowsError(try BoxLimitInput.parseDollars(text, locale: Locale(identifier: "en_US")).get(), text)
        }
        for text in ["", "0", "4", "121", "20.5", "-20", "99999999999999999999"] {
            XCTAssertThrowsError(try BoxLimitInput.parseIdleMinutes(text).get(), text)
        }
    }

    func testTheCostSentenceFollowsTheLimits() {
        let text = BoxLimits(idleMinutes: 33, silentMinutes: 44, dailyDollars: 3).costSentence
        for part in ["$0.036 an hour", "33 minutes with no agent", "44 minutes", "$3.00", "2 minutes after"] {
            XCTAssertTrue(text.contains(part), "\(part) is missing in: \(text)")
        }
    }

    func testTodaysSpendComesFromTakosRecordAndABrokenOneIsNotZero() async throws {
        let (setup, _) = make()
        await setup.refresh()
        XCTAssertEqual(setup.facts?.spentToday, 0)
        try write(CloudFile.usage, "not json")
        await setup.refresh()
        XCTAssertNotNil(setup.facts)
        XCTAssertNil(setup.facts?.spentToday)
    }
}
