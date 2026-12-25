import Foundation
import XCTest
@testable import Tako

/// A project's env files on their way to its box: found, asked about, put in place, and never in
/// anybody's way there.
@MainActor
final class CarryEnvTests: XCTestCase {
    func testSessionEnvTimeoutRejectsLateApproval() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var plan = scene.plan("timed")
        plan.firstStart = false
        plan.sessionEnv = true
        var answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { _ in await withCheckedContinuation { answer = $0 } }
        scene.carry.pause = { seconds in XCTAssertEqual(seconds, MoveYes.lasts) }
        let sent = await scene.send(plan)
        scene.fail(plan)
        XCTAssertTrue(sent.sessionEnvFailed)
        XCTAssertTrue(sent.parcels.isEmpty)
        try XCTUnwrap(answer).resume(returning: [".env"])
        await Task.yield()
        XCTAssertTrue(try CarryRecord.read(scene.directory).env.isEmpty)
    }

    func testSessionEnvCancellationDismissesPendingQuestion() async throws {
        let scene = try CarryScene(), id = UUID()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var plan = scene.plan(id.uuidString)
        plan.firstStart = false
        plan.sessionEnv = true
        var answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { _ in await withCheckedContinuation { answer = $0 } }
        let task = Task { await scene.send(plan) }
        try await waitFor { answer != nil }
        scene.carry.cancelSessionEnv(id)
        let sent = await task.value
        scene.fail(plan)
        XCTAssertTrue(sent.sessionEnvFailed)
        XCTAssertTrue(sent.parcels.isEmpty)
        try XCTUnwrap(answer).resume(returning: [".env"])
        await Task.yield()
        XCTAssertTrue(try CarryRecord.read(scene.directory).env.isEmpty)
    }

    func testSessionEnvRetryReusesPathsOnlyAndAsksForNewFiles() async throws {
        let scene = try CarryScene()
        var plan = scene.plan("retry")
        plan.firstStart = false
        plan.sessionEnv = true
        scene.mac.write(scene.root, ".env", "A=old\n")
        scene.mac.write(scene.root, ".env.production", "B=private\n")
        var questions: [[String]] = []
        scene.carry.ask = { question in
            questions.append(question.files.map(\.path))
            return [".env"]
        }
        _ = await scene.carry.gather(plan, attended: true, note: { _ in })
        scene.fail(plan)
        scene.carry.rememberSessionEnvForRetry(plan)
        XCTAssertTrue(try CarryRecord.read(scene.directory).env.isEmpty)
        scene.mac.write(scene.root, ".env", "A=new\n")
        scene.mac.write(scene.root, ".env.local", "C=private\n")
        try await scene.start(plan)
        XCTAssertEqual(questions, [[".env", ".env.production"], [".env.local"]])
        XCTAssertEqual(scene.onBox(".env", in: "retry"), "A=new\n")
        XCTAssertNil(scene.onBox(".env.production", in: "retry"))
        XCTAssertNil(scene.onBox(".env.local", in: "retry"))
        XCTAssertNil(try CarryRecord.read(scene.directory).env[plan.project.key])
    }

    func testSessionEnvRetryExpiresAndHonorsRevocation() async throws {
        let scene = try CarryScene()
        var plan = scene.plan("retry")
        plan.firstStart = false
        plan.sessionEnv = true
        scene.mac.write(scene.root, ".env", "A=1\n")
        var now = Date(), questions = 0
        scene.carry.now = { now }
        scene.carry.ask = { _ in questions += 1; return [".env"] }
        func retry() async {
            _ = await scene.carry.gather(plan, attended: true, note: { _ in })
            scene.fail(plan)
            scene.carry.rememberSessionEnvForRetry(plan)
        }
        await retry()
        now.addTimeInterval(MoveYes.lasts / 2)
        await retry()
        XCTAssertEqual(questions, 1)
        now.addTimeInterval(MoveYes.lasts / 2)
        await retry()
        XCTAssertEqual(questions, 2, "a retry cannot extend the first yes")
        var record = try CarryRecord.read(scene.directory)
        record.env[plan.project.key] = EnvChoice(send: [], keep: [".env"])
        try record.write(scene.directory)
        let sent = await scene.send(plan)
        scene.fail(plan)
        XCTAssertFalse(sent.parcels.contains { $0.hasPrefix("env:") })
        XCTAssertEqual(questions, 2)
        scene.carry.forgetSessionEnv(plan)
        XCTAssertEqual(try CarryRecord.read(scene.directory), record)
    }

    func testSessionEnvIsInMemoryAndRemovedWhenClosed() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "KEY=fixture\n")
        scene.carry.ask = { question in
            XCTAssertTrue(question.sessionOnly)
            return [".env"]
        }
        var plan = scene.plan("moved")
        plan.sessionEnv = true
        _ = try await scene.start(plan)
        let file = scene.place("moved") + "/.env"
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "KEY=fixture\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.clone + "/.env"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.home.path + "/.tako/carry/env-repo"))
        let cleared = try await scene.box.run("bx", command: BoxSignIn.clearScript, env: [:], stdin: nil, timeoutSeconds: 5)
        XCTAssertTrue(cleared.succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        plan.firstStart = false
        scene.carry.ask = { _ in XCTFail("reconnect asked again"); return nil }
        _ = try await scene.start(plan, attended: false)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "KEY=fixture\n")
        _ = try await scene.box.run("bx", command: BoxSignIn.release(plan.tmuxSession), env: [:], stdin: nil, timeoutSeconds: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        scene.carry.forgetSessionEnv(plan)
        XCTAssertTrue(try CarryRecord.read(scene.directory).env.isEmpty)
    }

    private func mode(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int
    }

    // MARK: - Finding and deciding

    func testEnvFilesAreFoundByNameAndNothingElse() throws {
        let scene = try CarryScene()
        for path in [".env", "apps/web/.env.local", "apps/api/.env.production", "node_modules/x/.env", "dist/.env", ".env.example", ".env.local.sample", ".env.bak"] {
            scene.mac.write(scene.root, path, "A=1\nexport B = two\n# C=3\n\nnot a variable\n")
        }
        scene.mac.write(scene.root, "loose/prod.env", "X=1\n")
        scene.mac.write(scene.userHome, ".ssh/id_test", "k\n")
        try FileManager.default.createSymbolicLink(atPath: scene.root + "/.env.link", withDestinationPath: scene.userHome + "/.ssh/id_test")
        scene.mac.write(scene.mac.folder, "shared/.env", "S=1\n")
        try FileManager.default.createSymbolicLink(atPath: scene.root + "/.env.shared", withDestinationPath: scene.mac.folder + "/shared/.env")
        scene.mac.write(scene.root, ".env.huge", String(repeating: "A=1\n", count: 100_000))

        let found = try XCTUnwrap(EnvFiles.find(in: scene.root, home: scene.userHome))
        XCTAssertEqual(found.files.map(\.path), [".env", ".env.shared", "apps/api/.env.production", "apps/web/.env.local", "loose/prod.env"])
        XCTAssertEqual(found.files.first?.summary, ".env (2 variables)")
        XCTAssertEqual(found.files.filter(\.looksLikeProduction).map(\.path), ["apps/api/.env.production", "loose/prod.env"])
        XCTAssertEqual(found.leftOut.map(\.path), [".env.huge", ".env.link"])
        XCTAssertNil(EnvFiles.find(in: scene.mac.folder + "/missing"))
    }

    func testAnAnswerCoversWhatWasAskedAndANewFileIsAskedAbout() {
        let files = [".env", ".env.production"].map { EnvFile(path: $0, contents: Data()) }
        XCTAssertEqual(EnvChoice.sort(files, by: nil).new, files)
        let choice = EnvChoice().answered(asked: files.map(\.path), picked: [".env"])
        XCTAssertEqual(EnvChoice.sort(files, by: choice).send.map(\.path), [".env"])
        XCTAssertEqual(EnvChoice.sort(files, by: choice).new, [])
        let new = EnvFile(path: "apps/web/.env", contents: Data())
        XCTAssertEqual(EnvChoice.sort(files + [new], by: choice).new, [new])
        XCTAssertEqual(EnvChoice.sort(files, by: choice.answered(asked: files.map(\.path), picked: [])).send, [], "a yes can be taken back")
    }

    // MARK: - Asking

    func testTheUserIsAskedOnceAndTheirChoiceIsKept() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.mac.write(scene.root, ".env.production", "P=1\n")
        var asked: [EnvQuestion] = []
        scene.carry.ask = { asked.append($0); return $0.ticked }
        try await scene.start(scene.plan("one"))
        XCTAssertEqual(asked.map { $0.files.map(\.path) }, [[".env", ".env.production"]])
        XCTAssertEqual(asked.first?.ticked, [".env"], "production is the user's to tick")
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n")
        XCTAssertNil(scene.onBox(".env.production", in: "one"))
        XCTAssertTrue(scene.notes.contains("Env files sent to the box, as you agreed: .env (1 variable)."), "\(scene.notes)")

        let calls = scene.box.calls.count
        try await scene.start(scene.plan("two"))
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(scene.box.calls.count, calls + 1, "nothing changed, so nothing is sent")
        XCTAssertEqual(scene.onBox(".env", in: "two"), "A=1\n", "a new worktree gets what the box has")

        // Somebody who isn't there is never asked, and what was agreed still goes.
        scene.mac.write(scene.root, ".env", "A=2\n")
        try await scene.start(scene.plan("three"), attended: false)
        XCTAssertEqual(asked.count, 1)
        for agent in [nil, "one", "two", "three"] { XCTAssertEqual(scene.onBox(".env", in: agent), "A=2\n") }
    }

    func testOneAnswerHoldsForAllOfTheProjectsBoxes() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var asked = 0, notes: [String] = []
        scene.carry.ask = { asked += 1; return $0.ticked }
        for number in 1...3 {
            var plan = scene.plan("agent\(number)")
            plan.box = number
            let load = await scene.carry.gather(plan, attended: number == 1) { notes.append($0) }
            let sent = await scene.carry.send(load, plan: plan, to: "bx_\(number)") { notes.append($0) }
            scene.carry.finish(plan, sent: nil, output: nil) { notes.append($0) }
            XCTAssertNotNil(sent.digests[.env], "box \(number) has none yet: \(notes)")
        }
        XCTAssertEqual(asked, 1)
    }

    func testWithNobodyThereTheAgentStartsWithoutAndSaysSo() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        try await scene.start(scene.plan("one"), attended: false)
        XCTAssertNil(scene.onBox(".env", in: "one"))
        XCTAssertTrue(scene.notes.contains { $0.contains("haven't been asked yet: .env.") }, "\(scene.notes)")
        XCTAssertNil(try CarryRecord.read(scene.directory).env.values.first, "not being asked is no answer")
    }

    func testWithNoWindowToAskInTheAgentStartsWithoutAndIsAskedAboutAgain() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { _ in nil }
        try await scene.start(scene.plan("one"))
        XCTAssertNil(scene.onBox(".env", in: "one"))
        XCTAssertTrue(scene.notes.contains { $0.contains("no window to ask in: .env.") }, "\(scene.notes)")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("two"))
        XCTAssertEqual(scene.onBox(".env", in: "two"), "A=1\n")
    }

    func testANoIsKeptAndSendsNothing() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var asked = 0
        scene.carry.ask = { _ in asked += 1; return [] }
        try await scene.start(scene.plan("one"))
        try await scene.start(scene.plan("two"))
        XCTAssertEqual(asked, 1)
        XCTAssertNil(scene.onBox(".env", in: "two"))
    }

    /// A project can have several boxes: one answer, and every box gets the files once.
    func testAnotherBoxOfTheProjectGetsTheFilesWithoutAsking() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var asked = 0
        scene.carry.ask = { asked += 1; return $0.ticked }
        try await scene.start(scene.plan("one"))
        try await scene.start(scene.plan("two"), attended: false, on: "bx2")
        XCTAssertEqual(asked, 1)
        let there = scene.box.home(of: "bx2").path + "/work/repo/.tako/worktrees/two/.env"
        XCTAssertEqual(try String(contentsOfFile: there, encoding: .utf8), "A=1\n")
        XCTAssertEqual(Set(try CarryRecord.read(scene.directory).sent.keys), ["bx env", "bx2 env"])
    }

    /// Agents started together: one question, one reading and one upload of each kind for all.
    func testAgentsStartedTogetherShareOneQuestionAndOneUpload() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "mine\n")
        scene.mac.commit(scene.root, "mine.txt")
        var asked = 0
        scene.carry.ask = { asked += 1; return $0.ticked }
        let names = ["one", "two", "three", "four"]
        let starts = names.map { name in Task { try await scene.startBesides(scene.plan(name)) } }
        for start in starts { _ = try await start.value }
        XCTAssertEqual(asked, 1)
        for name in names {
            XCTAssertEqual(scene.onBox(".env", in: name), "A=1\n", name)
            XCTAssertNotNil(scene.onBox("mine.txt", in: name), name)
        }
        XCTAssertEqual(scene.box.calls.filter { $0.command.contains("base64 -d") }.count, 3, "work, setup and env files, once each")
        XCTAssertEqual(scene.notes.filter { $0.contains("Your own agent setup goes") }.count, 1)
        XCTAssertFalse(scene.notes.contains { $0.contains("incomplete") }, "\(scene.notes)")
        let left = try FileManager.default.contentsOfDirectory(atPath: scene.box.shm.path + "/tako-carry")
        XCTAssertEqual(left.count, 1, "only the commits stay in RAM, for agents still to come: \(left)")
    }

    /// Whatever the box's umask: the store holds the env files' contents and the hashes of all sent before.
    func testOnlyTheBoxsUserCanReadTheStore() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "mine\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        let store = scene.box.home.path + "/.tako/carry"
        let paths = try XCTUnwrap(FileManager.default.enumerator(atPath: store)).compactMap { $0 as? String }
        XCTAssertTrue(["env-repo/parcel", "env-repo/places", "setup/parcel"].allSatisfy { paths.contains($0) }, "\(paths)")
        XCTAssertEqual(paths.filter { (mode(store + "/" + $0) ?? 0o777) & 0o077 != 0 }, [])
    }

    // MARK: - Agents that share an upload depend on none of the others

    /// Env files, setup and a commit to send, already agreed to.
    private func sharing() throws -> CarryScene {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "mine\n")
        scene.mac.commit(scene.root, "mine.txt")
        scene.carry.ask = { $0.ticked }
        return scene
    }

    private func setupOnBox(_ scene: CarryScene) -> String? {
        try? String(contentsOfFile: scene.box.home.path + "/.claude/CLAUDE.md", encoding: .utf8)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    func testAnAgentThatFailsLeavesTheFilesToTheOthers() async throws {
        let scene = try sharing()
        let one = await scene.send(scene.plan("one"))
        let two = await scene.send(scene.plan("two"))
        XCTAssertEqual(one.parcels, two.parcels)
        scene.fail(scene.plan("one"))
        try await scene.setUp(scene.plan("two"), with: two)
        XCTAssertEqual(scene.onBox(".env", in: "two"), "A=1\n", "\(scene.notes)")
        XCTAssertNotNil(scene.onBox("mine.txt", in: "two"))
        XCTAssertEqual(setupOnBox(scene), "mine\n")
    }

    func testAnUploadThatFailsForOneIsMadeAgainForTheOther() async throws {
        let scene = try sharing()
        scene.box.refusesOnce = "shared-env-"
        let starts = ["one", "two"].map { name in Task { await scene.send(scene.plan(name)) } }
        var sent: [CloudCarry.Sent] = []
        for start in starts { sent.append(await start.value) }
        XCTAssertEqual(sent.filter { $0.digests[.env] != nil }.count, 1, "\(scene.notes)")
        XCTAssertEqual(scene.notes.filter { $0.contains("couldn't send the env files") }.count, 1)
        for (name, sent) in zip(["one", "two"], sent) { try await scene.setUp(scene.plan(name), with: sent) }
        for name in ["one", "two"] { XCTAssertEqual(scene.onBox(".env", in: name), "A=1\n", name) }
    }

    /// The box was stopped meanwhile, say, which empties its RAM.
    func testAnAgentThatJoinsAnUploadWhosePartsAreGoneSendsThemAgain() async throws {
        let scene = try sharing()
        let one = await scene.send(scene.plan("one"))
        try FileManager.default.removeItem(at: scene.box.shm.appendingPathComponent("tako-carry"))
        let two = await scene.send(scene.plan("two"))
        try await scene.setUp(scene.plan("two"), with: two)
        try await scene.setUp(scene.plan("one"), with: one)
        for name in ["one", "two"] {
            XCTAssertEqual(scene.onBox(".env", in: name), "A=1\n", name)
            XCTAssertNotNil(scene.onBox("mine.txt", in: name), name)
        }
        XCTAssertEqual(setupOnBox(scene), "mine\n")
        let uploads = scene.box.calls.filter { $0.command.contains("base64 -d") }.count
        XCTAssertEqual(uploads, 6)

        // Once the files are in place, a third needs neither the parts nor another upload.
        let three = await scene.send(scene.plan("three"))
        try await scene.setUp(scene.plan("three"), with: three)
        XCTAssertEqual(scene.onBox(".env", in: "three"), "A=1\n")
    }

    func testFilesThatVanishBeforeTheSetupFollowTheAgent() async throws {
        let scene = try sharing()
        let sent = await scene.send(scene.plan("one"))
        try FileManager.default.removeItem(at: scene.box.shm.appendingPathComponent("tako-carry"))
        let result = try await scene.setUp(scene.plan("one"), with: sent)
        XCTAssertTrue(BoxBootstrap.said("created", in: result.stdout), "the agent starts all the same")
        try await waitFor { scene.onBox(".env", in: "one") != nil && setupOnBox(scene) != nil && scene.notes.contains { $0.hasPrefix("Env files sent") } }
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n", "\(scene.notes)")
        XCTAssertEqual(setupOnBox(scene), "mine\n")
        XCTAssertTrue(scene.notes.contains { $0.contains("unpushed work arrived incomplete, so the agent starts from what is on GitHub") }, "\(scene.notes)")
    }

    /// The hash is of the parcel itself, and the box computes its own: other files under a known
    /// hash are not used, whoever put them there.
    func testABoxUsesNothingThatIsntWhatItsHashSays() async throws {
        let scene = try sharing()
        let sent = await scene.send(scene.plan("one"))
        let digest = try XCTUnwrap(sent.digests[.env])
        let other = CarryParcel(kind: .env, files: [CarryFile(path: ".env", contents: Data("A=other\n".utf8), mode: 0o600)])
        let part = scene.box.shm.path + "/tako-carry/" + BoxCarry.sharedFolder(.env, digest) + "/env/part.1"
        XCTAssertTrue(FileManager.default.fileExists(atPath: part))
        try other.data.write(to: URL(fileURLWithPath: part))
        let result = try await scene.setUp(scene.plan("one"), with: sent)
        XCTAssertTrue(BoxBootstrap.said("missing-env", in: result.stdout), result.stdout)
        XCTAssertFalse(BoxBootstrap.said("carried-env", in: result.stdout))
        try await waitFor { scene.onBox(".env", in: "one") != nil }
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n", "the real ones, sent again")
    }

    func testWhateverDiffersInAParcelGivesItAnotherHash() {
        func digest(_ path: String, _ text: String, _ mode: Int = 0o600) -> String {
            CarryParcel(kind: .env, files: [CarryFile(path: path, contents: Data(text.utf8), mode: mode)]).digest
        }
        let digests = [digest(".env", "A=1"), digest(".env", "A=2"), digest("a/.env", "A=1"), digest(".env", "A=1", 0o644), digest(".env", ""),
                       CarryParcel(kind: .env, files: []).digest]
        XCTAssertEqual(Set(digests).count, digests.count)
        // Nothing to keep in either is the same parcel twice, so the kind is in the folder's name.
        let none = CarryParcel(kind: .setup, files: []).digest
        XCTAssertEqual(none, digests.last)
        XCTAssertNotEqual(BoxCarry.sharedFolder(.setup, none), BoxCarry.sharedFolder(.env, none))
    }

    // MARK: - Late answers

    /// The question stays open: the start doesn't.
    func testAnAnswerThatComesLateStillSendsTheFiles() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { _ in await withCheckedContinuation { answer = $0 } }
        scene.carry.pause = { _ in }
        try await scene.start(scene.plan("one"))
        XCTAssertNil(scene.onBox(".env", in: "one"))
        XCTAssertTrue(scene.notes.contains { $0.contains("the agent starts without") }, "\(scene.notes)")
        try XCTUnwrap(answer).resume(returning: [".env"])
        for _ in 0..<200 where !scene.notes.contains(where: { $0.hasPrefix("Env files sent") }) { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n", "\(scene.notes)")
    }

    func testALateYesReachesEveryBoxThatStartedWithout() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        var answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { _ in await withCheckedContinuation { answer = $0 } }
        scene.carry.pause = { _ in }
        var second = scene.plan("two")
        second.box = 2
        try await scene.start(scene.plan("one"))
        try await scene.start(second, on: "bx2")
        try XCTUnwrap(answer).resume(returning: [".env"])
        let there = scene.box.home(of: "bx2").path + "/work/repo/.tako/worktrees/two/.env"
        for _ in 0..<200 where scene.onBox(".env", in: "one") == nil || !FileManager.default.fileExists(atPath: there) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n", "\(scene.notes)")
        XCTAssertEqual(try String(contentsOfFile: there, encoding: .utf8), "A=1\n", "\(scene.notes)")
    }

    func testANewFileIsAskedAboutWithoutHoldingTheStart() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        scene.mac.write(scene.root, "apps/web/.env.local", "W=1\n")
        var asked: EnvQuestion?, answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { asked = $0; return await withCheckedContinuation { answer = $0 } }
        scene.carry.pause = { _ in XCTFail("the start waits for nobody") }
        try await scene.start(scene.plan("two"))
        XCTAssertEqual(asked?.files.map(\.path), ["apps/web/.env.local"], "by name, and only the new one")
        XCTAssertEqual(scene.onBox(".env", in: "two"), "A=1\n")
        answer?.resume(returning: [])
    }

    /// An agent from before env files travelled: opening it again must not wait for an answer.
    func testAnAgentThatHasRunBeforeIsNotHeldByTheQuestion() async throws {
        let scene = try CarryScene()
        try await scene.start(scene.plan("one"))
        scene.mac.write(scene.root, ".env", "A=1\n")
        var answer: CheckedContinuation<Set<String>?, Never>?
        scene.carry.ask = { _ in await withCheckedContinuation { answer = $0 } }
        scene.carry.pause = { _ in XCTFail("the start waits for nobody") }
        var again = scene.plan("one")
        again.firstStart = false
        try await scene.start(again)
        XCTAssertNil(scene.onBox(".env", in: "one"))
        for _ in 0..<200 where answer == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        try XCTUnwrap(answer).resume(returning: [])
    }

    func testARecordThatCantBeReadSendsNothing() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        try CloudSettings.makePrivateFolder(scene.directory)
        let file = scene.directory.appendingPathComponent(CarryRecord.file)
        try "{".write(to: file, atomically: true, encoding: .utf8)
        try await scene.start(scene.plan("one"))
        XCTAssertNil(scene.onBox(".env", in: "one"))
        XCTAssertTrue(scene.notes.contains { $0.contains("can't read carry.json") }, "\(scene.notes)")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{")
    }

    // MARK: - On the box

    func testFilesArePrivateAndGitIgnoresThemThere() async throws {
        let scene = try CarryScene()
        // Not covered by the clone's rules: the exclude file has to do it.
        scene.mac.write(scene.root, "my app/[x]/prod.env", "A=1\n")
        scene.carry.ask = { Set($0.files.map(\.path)) }
        try await scene.start(scene.plan("one"))
        for agent in [nil, "one"] {
            let place = scene.place(agent)
            XCTAssertEqual(scene.onBox("my app/[x]/prod.env", in: agent), "A=1\n")
            XCTAssertEqual(mode(place + "/my app/[x]/prod.env"), 0o600)
            XCTAssertEqual(scene.mac.git(place, "status", "--porcelain"), "")
        }
        let exclude = try String(contentsOfFile: scene.clone + "/.git/info/exclude", encoding: .utf8)
        XCTAssertEqual(exclude.components(separatedBy: "prod.env").count, 2, "once, for all worktrees")
        XCTAssertEqual(mode(scene.box.home.path + "/.tako/carry"), 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.shm.path + "/tako-carry/tako-one"), "nothing stays in RAM")
    }

    func testAFileChangedOnTheBoxStaysAndIsNamed() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        scene.mac.write(scene.place("one"), ".env", "A=box\n")
        try await scene.start(scene.plan("two"))
        XCTAssertFalse(scene.notes.contains { $0.contains("Changed on the box") }, "this Mac has nothing newer")
        scene.mac.write(scene.root, ".env", "A=2\n")
        try await scene.start(scene.plan("three"))
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=box\n")
        XCTAssertEqual(scene.onBox(".env", in: "two"), "A=2\n")
        XCTAssertTrue(scene.notes.contains { $0.contains("Changed on the box") && $0.contains(": .env.") }, "\(scene.notes)")
    }

    func testAWithdrawnFileIsTakenBackUnlessItWasChangedThere() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        try await scene.start(scene.plan("two"))
        scene.mac.write(scene.place("one"), ".env", "A=box\n")
        var record = try CarryRecord.read(scene.directory)
        let key = scene.plan("one").project.key
        record.env[key] = record.env[key]?.answered(asked: [".env"], picked: [])
        try record.write(scene.directory)
        try await scene.start(scene.plan("three"))
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=box\n")
        for agent in [nil, "two", "three"] { XCTAssertNil(scene.onBox(".env", in: agent)) }
        XCTAssertTrue(scene.notes.contains { $0.contains("removed from the box: .env.") }, "\(scene.notes)")
    }

    func testAFileTheRepositoryTracksThereIsLeftAlone() async throws {
        let scene = try CarryScene()
        // Committed on GitHub, but not in this Mac's older checkout.
        let other = scene.mac.folder + "/other"
        scene.mac.git(scene.mac.folder, "clone", "-q", scene.mac.folder + "/origin.git", other)
        scene.mac.write(other, "config.env", "theirs\n")
        scene.mac.git(other, "add", "-f", "config.env")
        scene.mac.git(other, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "env")
        scene.mac.git(other, "push", "-q", "origin", "HEAD:main")
        scene.mac.write(scene.root, "config.env", "mine\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        XCTAssertEqual(scene.onBox("config.env"), "theirs\n")
        XCTAssertTrue(scene.notes.contains { $0.contains("git there would commit it: config.env.") }, "\(scene.notes)")
    }

    /// An agent that is still running keeps the files it started with; the next start brings news.
    func testARunningAgentsFilesAreNotChangedUnderIt() async throws {
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "A=1\n")
        scene.carry.ask = { $0.ticked }
        try await scene.start(scene.plan("one"))
        scene.mac.write(scene.root, ".env", "A=2\n")
        var again = scene.plan("one")
        again.firstStart = false
        let result = try await scene.start(again)
        XCTAssertEqual(result.stdout, "attached\n")
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=1\n")
        scene.box.endAgents()
        try await scene.start(again)
        XCTAssertEqual(scene.onBox(".env", in: "one"), "A=2\n")
    }

    // MARK: - Values

    /// A value is in standard input, base64, and in the file on the box. Nowhere else.
    func testNoValueIsInACommandANoteAnErrorOrTheRecord() async throws {
        let secret = "canary-7f3a9b"
        let scene = try CarryScene()
        scene.mac.write(scene.root, ".env", "TOKEN=\(secret)\n")
        scene.mac.write(scene.root, "notes.txt", "-----BEGIN PRIVATE KEY-----\n\(secret)\n")
        scene.mac.write(scene.userHome, ".claude/CLAUDE.md", "key: ghp_\(String(repeating: "a1", count: 18))\(secret)\n")
        scene.carry.ask = { $0.ticked }
        var said: [String] = []
        try await scene.start(scene.plan("one"))
        said += scene.notes
        scene.mac.write(scene.place("one"), ".env", "TOKEN=\(secret)-box\n")
        scene.mac.write(scene.root, ".env", "TOKEN=\(secret)-2\n")
        try await scene.start(scene.plan("two"))
        said += scene.notes
        scene.mac.write(scene.root, ".env", "TOKEN=\(secret)-3\n")
        scene.box.refuses = "base64 -d"
        try await scene.start(scene.plan("three"))
        said += scene.notes
        XCTAssertTrue(said.contains { $0.contains("couldn't send the env files") }, "\(said)")
        XCTAssertEqual(scene.onBox(".env", in: "two"), "TOKEN=\(secret)-2\n")

        let encoded = Data("TOKEN=\(secret)".utf8).base64EncodedString().prefix(20)
        var seen = said + scene.box.outputs + scene.box.calls.flatMap { [$0.command] + $0.env.map { "\($0.key)=\($0.value)" } }
        for file in try FileManager.default.subpathsOfDirectory(atPath: scene.directory.path) {
            seen.append(try String(contentsOf: scene.directory.appendingPathComponent(file), encoding: .utf8))
        }
        for text in seen {
            XCTAssertFalse(text.contains(secret), text)
            XCTAssertFalse(text.contains(encoded), text)
        }
        XCTAssertNil(scene.onBox("notes.txt", in: "one"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.home.path + "/.claude/CLAUDE.md"))
    }
}
