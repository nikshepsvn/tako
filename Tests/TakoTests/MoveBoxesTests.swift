import Foundation
import XCTest
@testable import Tako

/// The box's end of a move as the app runs it: boxes that are started, stopped and counted by the
/// real BoxManager, each with a disk of its own.
@MainActor
final class MoveBoxesTests: XCTestCase {
    private func refused(_ scene: MoveScene, _ why: String, from: LaunchSpec? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await scene.move(from: from)
            XCTFail("it moved", file: file, line: line)
        } catch { XCTAssertTrue("\(error)".contains(why), "\(error)", file: file, line: line) }
        XCTAssertEqual(scene.held, 0, "the box may stop again", file: file, line: line)
        XCTAssertEqual(scene.journal.unfinished().records, [], file: file, line: line)
    }

    // MARK: - Money

    func testNoBoxStartsForAMoveThatWasntToldThePrice() async throws {
        let scene = try MoveScene()
        scene.mayStart = false
        await refused(scene, "haven't agreed to what starting it costs")
        XCTAssertEqual(scene.boat.count("create") + scene.boat.count("resume"), 0)
        XCTAssertEqual(scene.agent.did, ["save"])
    }

    /// GitHub's sign-in is asked for as it is for a new agent: before there is a box to pay for.
    func testAProjectABoxCantCopyIsAskedAboutBeforeABoxStarts() async throws {
        let scene = try MoveScene(), consent = GitHubConsent()
        var isShared = false, looks = 0, answers = [false, true]
        consent.look = { _ in .needsSignIn }
        consent.hasSignIn = { true }
        consent.isShared = { isShared }
        consent.share = { isShared = true }
        func settle(isThere: Bool) {
            scene.mayRead = { [unowned scene] project in
                looks += 1
                XCTAssertEqual(scene.boat.count("create"), 0)
                try await consent.settle(project.name, url: "https://github.com/me/web.git", agent: "1", ask: isThere ? { _, _ in answers.removeFirst() } : nil)
            }
        }
        for isThere in [false, true] {
            settle(isThere: isThere)
            await refused(scene, "No box was started for it")
            XCTAssertFalse(isShared)
            XCTAssertEqual(scene.boat.count("create"), 0)
            XCTAssertFalse(scene.agent.shown.contains("Packing its work and conversation"))
            XCTAssertEqual(Set(scene.agent.did), ["save"])
        }
        XCTAssertEqual(answers, [true], "nobody there is no question")
        let cloud = try await scene.move()
        XCTAssertTrue(isShared)
        // The box has its clone, and the way home needs none.
        scene.agent.spec = cloud
        scene.agent.spec = try await scene.move(from: cloud)
        XCTAssertEqual(looks, 3)
    }

    func testStoppingTheMoveTakesTheQuestionDown() async throws {
        let scene = try MoveScene()
        var isGone = false
        scene.mayRead = { [unowned scene] _ in
            scene.current?.cancel()
            while !Task.isCancelled { await Task.yield() }
            isGone = true
            throw CancellationError()
        }
        await refused(scene, "you stopped the move")
        for _ in 0..<500 where !isGone { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(isGone)
        XCTAssertEqual(scene.boat.count("create"), 0)
    }

    func testAnotherBoxIsAskedAboutTooAndThePriceComesLast() async throws {
        let scene = try MoveScene(), agent = scene.agent
        var order: [String] = []
        scene.mayRead = { order.append("read \($0.box)") }
        agent.settles = [2, 2].map { box in { project in
            order.append("price")
            var other = project
            other.box = box
            return MoveSettled(project: other)
        } }
        _ = try? await scene.move()
        XCTAssertEqual(order, ["read 1", "price", "read 2", "price"])
    }

    // MARK: - A box that is still being set up

    /// A new agent's box clones while this Mac still reads what goes along, in a script of its own.
    func testAMoveWaitsForACloneThatRunsByItself() async throws {
        let scene = try MoveScene(), box = scene.box, root = box.root.path
        box.stub("git", #"""
        case " $* " in
          *" clone "*) echo clone >> "$ROOT/git-did"; while [ ! -f "$ROOT/go" ]; do /bin/sleep 0.05; done; /usr/bin/git "$@" || exit; echo cloned >> "$ROOT/git-did"; exit ;;
          *" worktree add "*) echo worktree >> "$ROOT/git-did" ;;
        esac
        exec /usr/bin/git "$@"
        """#)
        func did() -> [String] { ((try? String(contentsOfFile: root + "/git-did", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func until(_ isSo: () -> Bool) async throws { for _ in 0..<1000 where !isSo() { try await Task.sleep(nanoseconds: 5_000_000) } }

        let files = RemoteAgentConfig(port: ControlLink.boxPort, home: box.home.path).files()
        let env = BoxBootstrap.environment(for: scene.scene.plan("other"), secrets: [:], home: box.home.path)
        let clone = Task.detached { try await box.run("bx", command: BoxBootstrap.script(files: files, boxOnly: true), env: env, stdin: "", timeoutSeconds: 60) }
        try await until { did() == ["clone"] }
        let move = Task { try await scene.move() }
        try await until { box.calls.contains { $0.env["TAKO_HOLD"] != nil } }
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(did(), ["clone"], "nothing is put beside a clone that isn't there yet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.scene.clone))
        FileManager.default.createFile(atPath: root + "/go", contents: nil)
        let cloned = try await clone.value, cloud = try await move.value
        XCTAssertTrue(BoxBootstrap.said("box-ready", in: cloned.stdout), cloned.stderr)
        XCTAssertEqual(did(), ["clone", "cloned", "worktree"], "one clone, and the agent's folder after it")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scene.onBox(cloud)))
    }

    func testABoxThatStopsMidwayIsntStartedAgain() async throws {
        let scene = try MoveScene()
        scene.afterFill = { _ in for id in scene.boat.boxes.keys { scene.boat.boxes[id]?.state = .archived } }
        do { _ = try await scene.move(); XCTFail("it moved") } catch {}
        XCTAssertEqual(scene.boat.count("resume"), 0)
        XCTAssertEqual(scene.agent.did, ["save"], "the one here was never touched")
        XCTAssertEqual(scene.held, 0)
    }

    func testABoxThatCantBeReachedIsLetGoOf() async throws {
        let scene = try MoveScene()
        scene.linkFails = true
        await refused(scene, "no link")
        XCTAssertEqual(scene.agent.did, ["save"])
        XCTAssertEqual(scene.log, [])
    }

    /// boat takes only so many starts; the card said "Reaching the cloud box" for up to three minutes.
    func testTheCardSaysThatBoatMakesTheStartWait() async throws {
        let scene = try MoveScene()
        scene.boat.failures["create"] = [.startRate(limit: 25, window: "hour", retryAfter: 40)]
        _ = try await scene.move()
        let shown = scene.agent.shown
        let wait = try XCTUnwrap(shown.firstIndex(of: "boat allows 25 starts an hour; next try in 40 s"), "\(shown)")
        XCTAssertTrue(shown[wait...].contains("Sending its work and conversation"), "and then goes on")
        XCTAssertEqual(scene.boat.count("create"), 2)
    }

    func testAMoveStoppedWhileItWaitsStartsNoBox() async throws {
        let scene = try MoveScene()
        scene.boat.failures["create"] = [.startRate(limit: 25, window: "hour", retryAfter: 40)]
        scene.card.whileWaiting = { [weak scene] in scene?.current?.cancel() }
        await refused(scene, "you stopped the move")
        XCTAssertEqual(scene.boat.count("create"), 1, "nothing is paid for")
        XCTAssertEqual(scene.agent.shown.last, "Stopping the move")
        XCTAssertEqual(scene.agent.did, ["save"])
    }

    /// Others on that box are open and idle, and on the way home so is the moving agent itself: none
    /// of them asked for this start.
    func testOpenPanesDontKeepTheStartOfAStoppedMove() async throws {
        let scene = try MoveScene()
        scene.card.panes = [UUID(), scene.agent.spec.id]
        scene.boat.failures["create"] = [.startRate(limit: 25, window: "hour", retryAfter: 40)]
        scene.card.whileWaiting = { [weak scene] in scene?.current?.cancel() }
        await refused(scene, "you stopped the move")
        XCTAssertEqual(scene.boat.count("create"), 1)

        scene.card.whileWaiting = {}
        let cloud = try await scene.move()
        try await scene.boxes.stop(scene.project)
        let starts = scene.boat.count("resume")
        scene.boat.failures["resume"] = [.startRate(limit: 25, window: "hour", retryAfter: 40)]
        scene.card.whileWaiting = { [weak scene] in scene?.current?.cancel() }
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch { XCTAssertTrue("\(error)".contains("you stopped the move"), "\(error)") }
        XCTAssertEqual(scene.boat.count("resume"), starts + 1, "the one boat put off, and none after it")
    }

    func testAMoveAsksBeforeAStartThatCostsExtra() async throws {
        let full = BoxAccountLimits(hour: .init(limit: 25, remaining: 0), nextStartDollars: 0.05)
        for (answer, why) in [(false, "You can try again later"), (nil, "Move it again when you are at this Mac")] as [(Bool?, String)] {
            let scene = try MoveScene()
            scene.boat.onLimits = { full }
            scene.card.pays = answer
            await refused(scene, why)
            XCTAssertEqual(scene.boat.count("create"), 0)
        }
        let scene = try MoveScene()
        scene.boat.onLimits = { full }
        scene.card.pays = true
        _ = try await scene.move()
        XCTAssertEqual(scene.boat.count("create"), 1)
        XCTAssertFalse(scene.moves?.mayAsk(on: scene.project.key) ?? true, "one click, one question")
        let extra = await scene.boxes.ledger.extraStarts?.map(\.dollars)
        XCTAssertEqual(extra, [0.05], "and it counts towards today's limit")
    }

    // MARK: - Who may reach Tako

    func testTheBoxsCopyReachesTakoOnlyWhileItCounts() async throws {
        let scene = try MoveScene()
        let cloud = try await scene.move()
        XCTAssertEqual(scene.log, ["admit \(scene.project.projectKey)", "signed in"])
        scene.log = []
        _ = try await scene.move(from: cloud)
        XCTAssertEqual(scene.log, ["forget"])
        XCTAssertFalse(scene.box.isRunning(scene.tmux))
        XCTAssertEqual(scene.held, 0)

        let failing = try MoveScene()
        failing.onStart = { false }
        await refused(failing, "didn't report in")
        XCTAssertEqual(failing.log.last, "forget")
        XCTAssertFalse(failing.box.isRunning(failing.tmux))
    }

    // MARK: - Signing in

    func testAnAccountThatIsntSignedInThereStaysHere() async throws {
        let scene = try MoveScene()
        scene.signsIn(false)
        await refused(scene, "Claude Code isn't signed in on its cloud box yet")
        XCTAssertEqual(scene.agent.did, ["save"], "before anything here ends")
        XCTAssertEqual(scene.boxTalks(), [], "and before the conversation goes")
        XCTAssertEqual(scene.askedToSignIn(), ["default"])
        XCTAssertFalse(scene.box.calls.contains { $0.command.contains("/tako-carry/") || $0.env["TAKO_HOLD"] != nil })
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: scene.box.home.path + "/.tako/bin/claude"))
        XCTAssertFalse(scene.log.contains { $0.hasPrefix("admit") })
    }

    func testSignedOutNamedAccountOnWarmBoxStopsBeforeUpload() async throws {
        let scene = try MoveScene()
        scene.agent.spec.account = "work"
        scene.signsIn(false)
        let box = try await scene.boxes.ensureRunning(scene.project, .start)
        await scene.boxes.markBootstrapped(scene.project, version: BoxBootstrap.version)
        do {
            _ = try await scene.move()
            XCTFail("it moved")
        } catch let failure as MoveFailure {
            XCTAssertEqual(failure.login, MoveLogin(box: box.boxID, kind: .claude, account: "work"))
        }
        XCTAssertEqual(scene.askedToSignIn(), [scene.box.home.path + "/.tako/accounts/claude-box/work"])
        XCTAssertFalse(scene.box.calls.contains { $0.command.contains("/tako-carry/") || $0.env["TAKO_HOLD"] != nil })
        XCTAssertEqual(scene.held, 0)
    }

    /// It was shared when the move began, and isn't any more.
    func testASignInTheUserStoppedSharingIsntSent() async throws {
        let scene = try MoveScene()
        scene.lastCheck = { _ in BoxSignIn(kind: .claude, account: AgentAccount.defaultID, way: .box) }
        scene.agreedSignIn = BoxSignIn(kind: .claude, account: AgentAccount.defaultID, way: .sent, secret: Secret("kept-here"))
        _ = try await scene.move()
        XCTAssertFalse(scene.box.calls.contains { call in call.env.values.contains { $0.contains("kept-here") } || call.stdin?.contains("kept-here") == true })
        XCTAssertGreaterThan(scene.askedToSignIn().count, 1, "and the box's own sign-in was looked at before the agent started")
    }

    func testAnotherAccountsHistoryGoesToItsOwnFolder() async throws {
        let scene = try MoveScene()
        scene.agent.spec.account = "work"
        let kept = "file-history/\(MoveScene.id)/one"
        scene.mac.write(scene.home.path, kept, "before\n")
        let cloud = try await scene.move()
        let own = scene.box.home.path + "/.tako/accounts/claude-box/work"
        XCTAssertEqual(scene.askedToSignIn(), [own])
        XCTAssertEqual(try String(contentsOfFile: own + "/" + kept, encoding: .utf8), "before\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.home.path + "/.claude/" + kept))
        XCTAssertEqual(scene.boxTalks(), [scene.boxTalk(cloud)], "conversations are the box's, whatever the account")

        scene.mac.write(own, kept, "on the box\n")
        _ = try await scene.move(from: cloud)
        XCTAssertEqual(try String(contentsOfFile: scene.home.path + "/" + kept, encoding: .utf8), "on the box\n")
    }

    // MARK: - Several boxes

    func testItGoesToTheBoxItWasGivenAndComesBackFromThere() async throws {
        let scene = try MoveScene()
        // The project's first box runs too, and has nothing to do with this.
        _ = try await scene.boxes.ensureRunning(scene.project, .start)
        scene.project.box = 2
        let cloud = try await scene.move(crashAt: .switched, allowsCrash: true)
        XCTAssertNil(cloud)
        let record = try XCTUnwrap(scene.journal.unfinished().records.first)
        XCTAssertEqual(record.project.key, scene.project.key, "a crash finds the right box")
        XCTAssertEqual(record.home.cloudBox, scene.project.key)
        XCTAssertTrue(record.home.isCloud)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.home(of: "bx").path + "/work"), "nothing went to the first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scene.box.home(of: "bx2").path + "/work/repo/" + (CloudTransport.worktreeFolder(for: record.home) ?? "?")))

        // As the next launch does.
        scene.agent.spec = record.home
        let home = try await scene.move(from: record.home)
        XCTAssertNil(home.cloudBox)
        XCTAssertFalse(scene.box.isRunning(scene.tmux))
        let ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertNil(ended)
    }

    // MARK: - What still has to end

    func testOnlyASetupThatWorkedCountsAsHavingEndedAnything() async throws {
        let scene = try MoveScene()
        _ = try await scene.boxes.ensureRunning(scene.project, .start)
        await scene.boxes.endLater("tako-other", project: scene.project)
        scene.box.refuses = "TAKO_TMUX"
        do { _ = try await scene.move(); XCTFail("it moved") } catch {}
        var ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertEqual(ended, ["tako-other"], "its own copy was ended, the other wasn't")
        scene.box.refuses = nil
        _ = try await scene.move()
        ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertNil(ended)
    }

    /// The start may have been too late to be ended with the rest.
    func testACopyWhoseStartWasntAnsweredIsStillLookedFor() async throws {
        let scene = try MoveScene()
        scene.provider.losesStartsAnswer = true
        await refused(scene, "lost")
        XCTAssertFalse(scene.box.isRunning(scene.tmux))
        XCTAssertEqual(scene.agent.did, ["save"])
        var ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertEqual(ended, [scene.tmux])
        // It turns up after all, with no pane open for it.
        _ = try await scene.box.run("bx", command: "tmux new-session -d -s \(scene.tmux)", env: [:], stdin: nil, timeoutSeconds: 5)
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
        await scene.boxes.endStragglers(alive: [scene.tmux], open: [], project: scene.project)
        XCTAssertFalse(scene.box.isRunning(scene.tmux))
        ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertNil(ended)
        scene.provider.losesStartsAnswer = false
        _ = try await scene.move()
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
    }

    /// Until then no pane is there to say that somebody wants the box.
    func testTheBoxIsWantedForAsLongAsTheMoveTakes() async throws {
        let scene = try MoveScene()
        var seen: [Bool] = []
        scene.afterFill = { [unowned scene] _ in seen.append(scene.moves?.isAtWork(on: scene.project.key) == true) }
        _ = try await scene.move()
        XCTAssertEqual(seen, [true])
        XCTAssertEqual(scene.moves?.isAtWork(on: scene.project.key), false)
    }

    // MARK: - Two on one box, and what couldn't be cleaned up

    /// The second move to a box made the first one's "the box isn't up", in its clean-up as well.
    func testAMoveKeepsItsBoxWhateverAnotherOneDoes() async throws {
        let scene = try MoveScene()
        _ = try await scene.move()
        let moves = try XCTUnwrap(scene.moves), one = moves.places(mayStart: true, for: UUID()), two = moves.places(mayStart: true, for: UUID())
        _ = try await one.reach(scene.project)
        scene.linkFails = true
        do { _ = try await two.reach(scene.project); XCTFail("it has no link") } catch {}
        let said = try await one.run(scene.project, "echo here", [:])
        XCTAssertEqual(said.stdout, "here\n")
        two.leave(scene.project)
        XCTAssertTrue(moves.isAtWork(on: scene.project.key), "the first still needs it")
        one.leave(scene.project)
        XCTAssertFalse(moves.isAtWork(on: scene.project.key))
    }

    /// Fails once its folder is on the box, and then can't take that away again.
    private func leavesItsCopy(_ scene: MoveScene) async throws -> (MoveRecord, String) {
        scene.onStart = { scene.box.refuses = "git worktree remove"; return false }
        await refused(scene, "didn't report in")
        scene.onStart = { true }
        let record = try XCTUnwrap(scene.current?.record), folder = scene.onBox(try XCTUnwrap(record.new))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(scene.current?.left?.contains(try XCTUnwrap(record.copied).path), true, "the card says where: \(scene.current?.left ?? "-")")
        XCTAssertEqual(scene.journal.leftBehind(), [record])
        return (record, folder)
    }

    func testACopyThatCouldntBeTakenAwayIsTriedAgain() async throws {
        let scene = try MoveScene(), (_, folder) = try await leavesItsCopy(scene)
        // Where the agent is now can't be told.
        scene.box.refuses = nil
        scene.isListUnread = true
        await scene.moves?.tidy(scene.project)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
        scene.isListUnread = false
        scene.box.refuses = "git worktree remove"
        // Still out of reach.
        await scene.moves?.tidy(scene.project)
        XCTAssertEqual(scene.journal.leftBehind().count, 1)
        XCTAssertEqual(scene.told, [])
        scene.box.refuses = nil
        let marker = "tako-env-" + scene.tmux + "/fixture"
        scene.mac.write(scene.box.shm.path, marker, "fixture")
        await scene.moves?.tidy(scene.project)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scene.box.shm.appendingPathComponent(marker).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(scene.boxTalks(), [])
        XCTAssertEqual(scene.journal.leftBehind(), [])
        XCTAssertEqual(scene.told, ["The copy of its work that a move had left on the box is gone"])
    }

    func testTheAgentsNextMoveTakesItAwayFirst() async throws {
        let scene = try MoveScene(), (record, folder) = try await leavesItsCopy(scene)
        scene.box.refuses = nil
        let cloud = try await scene.move()
        XCTAssertEqual(scene.journal.leftBehind(), [])
        XCTAssertEqual(scene.onBox(cloud), folder, "the name is free again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
        // Written down once more, it is the agent's own place now.
        try scene.journal.leave(record)
        scene.agent.spec = cloud
        await scene.moves?.tidy(scene.project)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
    }

    /// The second box has a folder of the same name for it, and the first one's was forgotten.
    func testACopyOnAnotherBoxIsTakenAwayToo() async throws {
        let scene = try MoveScene(), first = scene.project, (record, folder) = try await leavesItsCopy(scene)
        scene.project.box = 2
        let cloud = try await scene.move()
        XCTAssertEqual(CloudTransport.worktreeFolder(for: cloud), record.copied?.path)
        scene.agent.spec = cloud
        scene.box.refuses = nil
        await scene.moves?.tidy(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(scene.journal.leftBehind(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: scene.box.home(of: "bx2").path + "/work/repo/" + (record.copied?.path ?? "?")))
    }

    /// The agent has moved there since, into another folder. Cleaning up the first must not end it.
    func testCleaningUpNeverEndsTheAgent() async throws {
        let scene = try MoveScene(), (_, folder) = try await leavesItsCopy(scene)
        let cloud = try await scene.move()
        XCTAssertNotEqual(scene.onBox(cloud), folder)
        scene.agent.spec = cloud
        scene.box.refuses = nil
        let marker = "tako-env-" + scene.tmux + "/fixture"
        scene.mac.write(scene.box.shm.path, marker, "fixture")
        await scene.moves?.tidy(scene.project)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scene.box.shm.appendingPathComponent(marker).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scene.onBox(cloud)))
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
        XCTAssertEqual(scene.boxTalks(), [scene.boxTalk(cloud)])
    }

    func testCleaningUpOnTheWayHomeNeverEndsTheAgentEither() async throws {
        let scene = try MoveScene(), (_, folder) = try await leavesItsCopy(scene)
        let cloud = try await scene.move()
        scene.agent.spec = cloud
        scene.box.refuses = nil
        let before = scene.box.calls.count
        _ = try await scene.move(from: cloud)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
        let cleaned = scene.box.calls.dropFirst(before).filter { $0.command == MoveScripts.takeBack }
        XCTAssertEqual(cleaned.map { $0.env["TAKO_LIVES"] }, ["1"])
    }

    /// The copy had run for a moment when the move failed, or somebody was in its folder.
    func testWhatWasMadeInTheCopyIsntDeletedWithIt() async throws {
        for (what, path) in [("nothing", ""), ("ignored", "out/deep/result.bin"), ("new", "new.txt"), ("commit", "")] {
            let scene = try MoveScene()
            scene.mac.write(scene.folder, ".gitignore", "out/\n.env\n")
            // As the env files that Tako sends along itself.
            scene.afterFill = { folder in scene.mac.write(folder, ".env", "A=1\n"); scene.mac.write(folder, "out/deep/before", "x\n") }
            scene.onStart = { [unowned scene] in
                guard let folder = (scene.current?.record.new).map(scene.onBox) else { return false }
                if !path.isEmpty { scene.mac.write(folder, path, "made there\n") }
                if what == "commit" { scene.mac.commit(folder, "made-there") }
                return false
            }
            await refused(scene, "didn't report in")
            let folder = scene.onBox(try XCTUnwrap(scene.current?.record.new)), isKept = what != "nothing"
            XCTAssertEqual(FileManager.default.fileExists(atPath: folder), isKept, what)
            XCTAssertEqual(scene.boxTalks().isEmpty, !isKept, what)
            XCTAssertEqual(scene.current?.left?.contains("has changes of its own, so it stays"), isKept ? true : nil, "\(what): \(scene.current?.left ?? "-")")
            XCTAssertEqual(scene.journal.leftBehind(), [], "\(what): it isn't tried again")
            if !path.isEmpty { XCTAssertEqual(try String(contentsOfFile: folder + "/" + path, encoding: .utf8), "made there\n") }
        }
    }

    func testAParcelThatCouldntBeTakenAwayIsTriedAgainToo() async throws {
        let scene = try MoveScene(), cloud = try await scene.move()
        scene.box.refuses = "refs/tako/move/$TAKO_SESSION\" | while"
        scene.agent.reports = false
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch {}
        XCTAssertNotEqual(scene.parcels(), [])
        XCTAssertEqual(scene.current?.left?.contains("What it had packed"), true)
        scene.box.refuses = nil
        scene.agent.spec = cloud
        await scene.moves?.tidy(scene.project)
        XCTAssertEqual(scene.parcels(), [])
        XCTAssertTrue(scene.box.isRunning(scene.tmux))
    }

    func testACopyThatCantBeEndedNowIsEndedLater() async throws {
        let scene = try MoveScene()
        let cloud = try await scene.move()
        scene.onLocalStart = { scene.box.refuses = "kill-session" }
        _ = try await scene.move(from: cloud)
        let ended = await scene.boxes.record(for: scene.project)?.ended
        XCTAssertEqual(ended, [scene.tmux])
    }
}

/// boat played by FakeBoxProvider, and what runs on its boxes by LocalBox: the first box made has
/// the disk "bx", the next "bx2".
final class MoveBoxProvider: BoxProvider, @unchecked Sendable {
    let box: LocalBox
    let boat = FakeBoxProvider()
    private let lock = NSLock()
    private var done: BoxCommandResult?
    /// The setup that starts the agent runs, and its answer never comes.
    var losesStartsAnswer = false

    init(_ box: LocalBox) { self.box = box }

    static func disk(_ id: String) -> String { id.contains("newa") ? "bx" : "bx2" }

    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        let result = try await box.run(Self.disk(id), command: command, env: env, stdin: stdin, timeoutSeconds: timeoutSeconds)
        if losesStartsAnswer, command.contains("tako-setup.lock"), env["TAKO_HOLD"] == nil { throw BoxError.http(status: 400, code: "test", message: "lost") }
        return result
    }
    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int {
        let result = try await run(id, command: command, env: env, stdin: stdin, timeoutSeconds: 600)
        lock.withLock { done = result }
        return 1
    }
    func status(_ id: String, process: Int) async throws -> BoxCommandStatus { lock.withLock { done.map { .done($0) } ?? .running(stdout: "") } }
    func cancel(_ id: String, process: Int) async throws {}

    func create(_ request: BoxCreateRequest) async throws -> BoxInfo { try await boat.create(request) }
    func info(_ id: String) async throws -> BoxInfo { try await boat.info(id) }
    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws { try await boat.resume(id, ttlSeconds: ttlSeconds, size: size) }
    func stop(_ id: String) async throws { try await boat.stop(id) }
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo { try await boat.fork(id, request) }
    func extend(_ id: String, ttlSeconds: Int) async throws { try await boat.extend(id, ttlSeconds: ttlSeconds) }
    func delete(_ id: String) async throws { try await boat.delete(id) }
    func limits() async throws -> BoxAccountLimits? { try await boat.limits() }
    func list(label: String, value: String) async throws -> [BoxInfo] { try await boat.list(label: label, value: value) }
    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess { try await boat.authorizeSSH(id, publicKey: publicKey) }
}
