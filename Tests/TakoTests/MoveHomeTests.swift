import Foundation
import XCTest
@testable import Tako

/// What an agent has besides its commits and changes: each of it arrives, or is refused by name.
@MainActor
final class MoveHomeTests: XCTestCase {
    private func refused(_ scene: MoveScene, from: LaunchSpec? = nil, _ parts: String..., did: [String] = ["save"], file: StaticString = #filePath, line: UInt = #line) async {
        scene.agent.did = []
        do {
            _ = try await scene.move(from: from)
            XCTFail("it moved", file: file, line: line)
        } catch { for part in parts { XCTAssertTrue("\(error)".contains(part), "\(error)", file: file, line: line) } }
        XCTAssertEqual(scene.agent.did, did, "it goes on where it was", file: file, line: line)
        XCTAssertEqual(scene.parcels(), [], "nothing waits on the box", file: file, line: line)
    }

    private func repository(_ scene: MoveScene, _ path: String) {
        scene.mac.git(scene.mac.folder, "init", "-q", "-b", "main", path)
        scene.mac.git(path, "config", "user.name", "t")
        scene.mac.git(path, "config", "user.email", "t@example.invalid")
        scene.mac.commit(path, "inside")
    }

    /// Something for a commit to be made as.
    private func moved(_ scene: MoveScene) async throws -> (spec: LaunchSpec, place: String) {
        let cloud = try await scene.move(), place = scene.onBox(cloud)
        scene.mac.git(place, "config", "user.name", "t")
        scene.mac.git(place, "config", "user.email", "t@example.invalid")
        return (cloud, place)
    }

    // MARK: - Refused by name, on both sides

    func testARepositoryInsideTheProjectIsRefusedOnBothSides() async throws {
        let scene = try MoveScene()
        repository(scene, scene.folder + "/sub")
        await refused(scene, "sub/", "a repository of its own")
        try FileManager.default.removeItem(atPath: scene.folder + "/sub")
        let (cloud, place) = try await moved(scene)
        repository(scene, place + "/sub")
        await refused(scene, from: cloud, "sub/", "a repository of its own")
        scene.mac.git(place, "add", "sub")
        await refused(scene, from: cloud, "sub")
    }

    func testAFoldersNameIsShownAsItIs() {
        XCTAssertEqual(MoveFailure.sentence("sub/ is a repository of its own"), "sub/ is a repository of its own.")
        XCTAssertEqual(MoveFailure.sentence("art.psd goes through a git filter"), "art.psd goes through a git filter.")
        XCTAssertEqual(MoveFailure.sentence("submodule mod has changes"), "Submodule mod has changes.")
    }

    /// Claude keeps the worktrees of its helpers inside the project. They are no part of this agent.
    func testAnotherWorktreeInsideTheFolderIsNoRepositoryOfItsOwn() async throws {
        let scene = try MoveScene()
        scene.mac.git(scene.root, "worktree", "add", "-q", "-b", "helper", scene.folder + "/helper")
        let (cloud, place) = try await moved(scene)
        XCTAssertFalse(FileManager.default.fileExists(atPath: place + "/helper"))
        scene.mac.git(place, "worktree", "add", "-q", "-b", "there", place + "/there")
        scene.mac.write(place, "new", "x\n")
        let home = try await scene.move(from: cloud)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.workPath + "/there"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.workPath + "/new"))
    }

    func testASubmoduleWithWorkOfItsOwnIsRefusedOnBothSides() async throws {
        let scene = try MoveScene(), allow = "protocol.file.allow=always"
        let module = scene.mac.folder + "/module"
        repository(scene, module)
        scene.mac.git(scene.folder, "-c", allow, "submodule", "add", "-q", module, "mod")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "module")
        let (cloud, place) = try await moved(scene)
        scene.mac.git(place, "-c", allow, "submodule", "update", "-q", "--init")
        scene.mac.git(place + "/mod", "config", "user.name", "t")
        scene.mac.git(place + "/mod", "config", "user.email", "t@example.invalid")
        scene.mac.write(place, "mod/dirty", "x\n")
        await refused(scene, from: cloud, "submodule mod")
        scene.mac.commit(place + "/mod", "dirty")
        await refused(scene, from: cloud, "submodule mod")
        // Now the project's own status says that nothing is left to do.
        scene.mac.git(place, "add", "mod")
        scene.mac.git(place, "commit", "-q", "-m", "pointer")
        await refused(scene, from: cloud, "submodule mod")
        scene.mac.git(place + "/mod", "push", "-q", "origin", "HEAD:refs/heads/pushed")
        let home = try await scene.move(from: cloud)
        XCTAssertEqual(scene.mac.git(home.workPath, "rev-parse", "HEAD:mod"), scene.mac.git(place + "/mod", "rev-parse", "HEAD"))

        let here = try MoveScene()
        repository(here, here.mac.folder + "/module")
        here.mac.git(here.folder, "-c", allow, "submodule", "add", "-q", here.mac.folder + "/module", "mod")
        here.mac.git(here.folder + "/mod", "config", "user.name", "t")
        here.mac.git(here.folder + "/mod", "config", "user.email", "t@example.invalid")
        here.mac.commit(here.folder + "/mod", "only here")
        here.mac.git(here.folder, "add", "-A")
        here.mac.git(here.folder, "commit", "-q", "-m", "module")
        await refused(here, "submodule mod")
        // Once that is pushed, a stash in it is no reason to stay: it stays here like the project's own.
        here.mac.git(here.folder + "/mod", "push", "-q", "origin", "HEAD:refs/heads/pushed")
        here.mac.write(here.folder, "mod/later", "x\n")
        here.mac.git(here.folder + "/mod", "stash", "push", "-q", "-u")
        _ = try await here.move()
    }

    /// Git sends a pointer in their place, to contents that only this side has.
    func testFilesInLfsAreRefusedAlsoOnceCommitted() async throws {
        let here = try MoveScene()
        here.mac.commit(here.folder, ".gitattributes", "*.psd filter=stand-in\n")
        here.mac.commit(here.folder, "art.psd")
        await refused(here, "art.psd goes through a git filter")

        let scene = try MoveScene()
        scene.mac.commit(scene.folder, ".gitattributes", "*.psd filter=stand-in\n")
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, "art.psd", "x\n")
        await refused(scene, from: cloud, "art.psd goes through a git filter")
        scene.mac.commit(place, "art.psd")
        await refused(scene, from: cloud, "art.psd goes through a git filter")
    }

    /// Git then stops with "the remote end hung up unexpectedly", and names no file.
    func testAFilterThatIsNotInstalledIsStillNamed() async throws {
        func breakFilter(_ scene: MoveScene, _ folder: String) {
            scene.mac.git(folder, "config", "filter.stand-in.clean", "no-such-filter clean")
            scene.mac.git(folder, "config", "filter.stand-in.process", "no-such-filter process")
            scene.mac.git(folder, "config", "filter.stand-in.required", "true")
        }
        let words = ["the file art.psd goes through a git filter", "Commit and push it first", "no-such-filter: command not found"]
        let here = try MoveScene()
        here.mac.commit(here.folder, ".gitattributes", "*.psd filter=stand-in\n")
        here.mac.commit(here.folder, "art.psd")
        here.mac.git(here.folder, "push", "-q", "origin", "HEAD:topic")
        breakFilter(here, here.folder)
        here.mac.write(here.folder, "art.psd", "changed\n")
        await refused(here, words[0], words[1], words[2])

        let scene = try MoveScene()
        scene.mac.commit(scene.folder, ".gitattributes", "*.psd filter=stand-in\n")
        scene.mac.commit(scene.folder, "art.psd")
        scene.mac.git(scene.folder, "push", "-q", "origin", "HEAD:topic")
        let (cloud, place) = try await moved(scene)
        breakFilter(scene, place)
        scene.mac.write(place, "art.psd", "changed\n")
        await refused(scene, from: cloud, words[0], words[1])
    }

    // MARK: - Staged although git ignores it

    func testAnIgnoredFileThatWasStagedArrivesAsItIsNow() async throws {
        let scene = try MoveScene()
        scene.mac.commit(scene.folder, ".gitignore", "gen.txt\nold.txt\n")
        scene.mac.write(scene.folder, "old.txt", "tracked once\n")
        scene.mac.git(scene.folder, "add", "-f", "old.txt")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "old")
        func change(_ folder: String, _ text: String) {
            scene.mac.write(folder, "gen.txt", text + " staged\n")
            scene.mac.git(folder, "add", "-f", "gen.txt")
            scene.mac.write(folder, "gen.txt", text + " edited again\n")
            scene.mac.git(folder, "rm", "-q", "--cached", "--ignore-unmatch", "old.txt")
        }
        func check(_ folder: String, _ text: String) {
            XCTAssertEqual(try? String(contentsOfFile: folder + "/gen.txt", encoding: .utf8), text + " edited again\n")
            XCTAssertEqual(scene.mac.git(folder, "show", ":gen.txt"), text + " staged")
            XCTAssertEqual(try? String(contentsOfFile: folder + "/old.txt", encoding: .utf8), "tracked once\n")
            XCTAssertEqual(scene.mac.git(folder, "ls-files", "old.txt"), "")
        }
        change(scene.folder, "here")
        let (cloud, place) = try await moved(scene)
        check(place, "here")
        change(place, "there")
        let home = try await scene.move(from: cloud)
        check(home.workPath, "there")
    }

    // MARK: - Stashes and other branches

    func testStashesAndOtherBranchesComeHome() async throws {
        let scene = try MoveScene()
        let (cloud, place) = try await moved(scene), own = scene.mac.git(place, "rev-parse", "--abbrev-ref", "HEAD")
        scene.mac.write(place, "a.txt", "set aside\n")
        scene.mac.git(place, "stash", "push", "-q", "-m", "half done")
        scene.mac.git(place, "checkout", "-q", "-b", "idea")
        scene.mac.commit(place, "idea.txt")
        scene.mac.git(place, "checkout", "-q", "-b", "main-too", own)
        scene.mac.commit(place, "second.txt")
        scene.mac.git(place, "checkout", "-q", own)
        // Another agent's, in a folder of its own there.
        scene.mac.git(place, "worktree", "add", "-q", "-b", "neighbour", scene.box.home.path + "/neighbour")
        scene.mac.commit(scene.box.home.path + "/neighbour", "theirs.txt")
        // This Mac has a branch of that name, with something else in it.
        scene.mac.git(scene.root, "branch", "idea")

        scene.agent.did = []
        scene.agent.allows = false
        scene.mac.write(place, ".mcp.json", "{}")
        let branches = scene.mac.git(scene.root, "for-each-ref")
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch {}
        XCTAssertEqual(scene.mac.git(scene.root, "for-each-ref"), branches, "after a no nothing of it stays")
        try FileManager.default.removeItem(atPath: place + "/.mcp.json")

        let home = try await scene.move(from: cloud), notice = try XCTUnwrap(scene.agent.saved.last ?? nil)
        XCTAssertEqual(scene.mac.git(scene.root, "show", "main-too:second.txt"), "second.txt")
        XCTAssertEqual(scene.mac.git(scene.root, "show", "idea-box:idea.txt"), "idea.txt")
        XCTAssertEqual(scene.mac.git(scene.root, "rev-parse", "idea"), scene.mac.git(scene.root, "rev-parse", "main"), "the user's own is as it was")
        XCTAssertEqual(scene.mac.git(scene.root, "stash", "list"), "", "the user's stashes stay theirs")
        let stash = home.workPath.split(separator: "/").last.map { $0 + "-stash-1" } ?? "?"
        for name in ["main-too", "idea-box", stash, "half done", "neighbour"] { XCTAssertTrue(notice.contains(name), "\(name): \(notice)") }
        scene.mac.git(home.workPath, "stash", "apply", "-q", stash)
        XCTAssertEqual(try String(contentsOfFile: home.workPath + "/a.txt", encoding: .utf8), "set aside\n")
        XCTAssertEqual(scene.mac.git(scene.root, "for-each-ref", "refs/tako"), "")
        XCTAssertEqual(scene.mac.git(place, "for-each-ref", "refs/tako/move"), "")
    }

    /// git takes such a branch for GitHub's main, a tag or a commit wherever that name is written.
    func testABranchThatWouldHideSomethingElseGetsAnotherName() async throws {
        let scene = try MoveScene()
        let (cloud, place) = try await moved(scene)
        scene.mac.git(scene.root, "tag", "v1")
        let evil = scene.mac.git(place, "commit-tree", "-p", "HEAD", "-m", "evil", "HEAD^{tree}")
        let names = ["origin/main": "origin-main-box", "Origin/later": "Origin-later-box", "origin": "origin-box", "v1": "v1-box", "HEAD": "HEAD-box",
                     "heads/main": "heads-main-box", "cafe": "cafe-box", "fine/name": "fine/name"]
        // One at a time: "origin" and "origin/main" can't be side by side.
        for (name, here) in names.sorted(by: { $0.key < $1.key }) {
            scene.agent.spec = cloud
            scene.mac.git(place, "update-ref", "refs/heads/" + name, evil)
            let before = scene.mac.git(scene.root, "rev-parse", "origin/main", "v1", "HEAD"), home = try await scene.move(from: cloud)
            XCTAssertEqual(scene.mac.git(scene.root, "for-each-ref", "--format=%(refname)", "--points-at", evil), "refs/heads/" + here)
            XCTAssertEqual(scene.mac.git(scene.root, "rev-parse", "origin/main", "v1", "HEAD"), before, name)
            XCTAssertEqual(scene.current?.branches, name == here ? here : "\(here) (\(name) on the box)", "the user is told")
            scene.mac.git(scene.root, "update-ref", "-d", "refs/heads/" + here)
            scene.mac.git(place, "update-ref", "-d", "refs/heads/" + name)
            XCTAssertFalse(home.isCloud)
        }
    }

    /// GitHub got that branch while the agent was away, and this Mac hears of it on the way.
    func testABranchThatIsNewOnGitHubKeepsItsNameToo() async throws {
        let scene = try MoveScene()
        let (cloud, place) = try await moved(scene)
        scene.mac.commit(place, "pushed")
        scene.mac.git(place, "push", "-q", "origin", "HEAD:refs/heads/fresh")
        scene.mac.git(place, "update-ref", "refs/heads/fresh", scene.mac.git(place, "commit-tree", "-p", "HEAD", "-m", "mine", "HEAD^{tree}"))
        XCTAssertFalse(branches(scene, at: scene.root).contains("fresh"))
        _ = try await scene.move(from: cloud)
        XCTAssertNotEqual(scene.mac.git(scene.root, "rev-parse", "-q", "--verify", "origin/fresh"), "")
        XCTAssertEqual(scene.current?.branches, "fresh-box (fresh on the box)")
        XCTAssertFalse(branches(scene, at: scene.root).contains("fresh"))
    }

    /// `git checkout develop` makes that branch from GitHub's, unless there is one: the box's.
    func testABranchGitHubHasToKeepsItsNameForGitHubs() async throws {
        let scene = try MoveScene()
        scene.mac.git(scene.root, "push", "-q", "origin", "main:develop", "main:team/next")
        scene.mac.git(scene.root, "fetch", "-q")
        let (cloud, place) = try await moved(scene), theirs = scene.mac.git(scene.root, "rev-parse", "origin/develop")
        for name in ["develop", "Team/Next", "ideas/new"] { scene.mac.git(place, "update-ref", "refs/heads/" + name, scene.mac.git(place, "commit-tree", "-p", "HEAD", "-m", name, "HEAD^{tree}")) }
        scene.mac.write(place, "a.txt", "set aside\n")
        scene.mac.git(place, "stash", "push", "-q", "-m", "half done")
        let home = try await scene.move(from: cloud), said = try XCTUnwrap(scene.current?.branches)
        for text in ["develop-box (develop on the box)", "Team-Next-box (Team/Next on the box)", "ideas/new", "\(home.worktreeName ?? "?")-stash-1 (a stash)"] {
            XCTAssertTrue(said.contains(text), "\(text): \(said)")
        }
        scene.mac.git(scene.root, "checkout", "-q", "develop")
        XCTAssertEqual(scene.mac.git(scene.root, "rev-parse", "HEAD"), theirs)
    }

    func testTheAgentsOwnBranchHidesNothingEither() throws {
        let git = try GitFixture()
        git.addOrigin()
        // Pushed already, as for a pull request: it keeps its name.
        git.git(git.root, "push", "-q", "origin", "main:topic")
        git.git(git.root, "fetch", "-q")
        var spec = LaunchSpec(label: "alpha", kind: .claude, cwd: git.root)
        spec.worktreeName = "alpha"
        for (own, here) in ["origin/main": "origin-main-box", "HEAD": "HEAD-2", "main": "main-2", "topic": "topic", "main/x": "main-x-box"] {
            spec.worktreeBranch = own
            XCTAssertEqual(CloudMove.onMac(spec, root: git.root, mode: .supervised).worktreeBranch, here)
        }
    }

    // MARK: - Files git is told not to look at

    func testEditsGitIsToldNotToSeeAreNamedOrComeAlong() async throws {
        let scene = try MoveScene(), names = ["assumed", "skipped", "same", "staged", "odd\nname", "gone", "sparse"]
        for name in names { scene.mac.write(scene.folder, "conf/" + name, "ok\n") }
        scene.mac.git(scene.folder, "add", "-A")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "conf")
        func hide(_ place: String) {
            scene.mac.write(place, "conf/staged", "staged\n")
            scene.mac.git(place, "add", "conf/staged")
            for name in ["assumed", "same", "staged", "odd\nname", "gone"] { scene.mac.git(place, "update-index", "--assume-unchanged", "conf/" + name) }
            for name in ["skipped", "sparse"] { scene.mac.git(place, "update-index", "--skip-worktree", "conf/" + name) }
            for name in ["assumed", "skipped", "odd\nname"] { scene.mac.write(place, "conf/" + name, "local\n") }
            for name in ["gone", "sparse"] { try? FileManager.default.removeItem(atPath: place + "/conf/" + name) }
        }
        hide(scene.folder)
        let flags = scene.mac.git(scene.folder, "ls-files", "-v", "conf")
        guard case .work(let work) = LocalWork.pack(scene.folder, base: nil) else { return XCTFail("nothing to send") }
        let hidden = work.leftOut.filter { $0.path.hasPrefix("conf/") }
        XCTAssertEqual(hidden.map(\.path).sorted(), ["conf/assumed", "conf/gone", "conf/odd\nname", "conf/skipped"])
        XCTAssertEqual(Set(hidden.map(\.why)), ["git is told to ignore changes to it"])
        let cloud = try await scene.move(), place = scene.onBox(cloud)
        XCTAssertEqual(scene.mac.git(scene.folder, "ls-files", "-v", "conf"), flags, "the user's own list is as it was")
        XCTAssertEqual(try String(contentsOfFile: place + "/conf/skipped", encoding: .utf8), "ok\n")
        XCTAssertEqual(scene.agent.saved.last??.contains("conf/assumed"), true, "the agent is told as well")

        // The box is given up one day, so from there they come along.
        scene.mac.git(place, "reset", "-q", "--hard")
        for name in ["assumed", "skipped"] {
            scene.mac.git(place, "update-index", name == "skipped" ? "--skip-worktree" : "--assume-unchanged", "conf/" + name)
            scene.mac.write(place, "conf/" + name, "from the box\n")
        }
        let home = try await scene.move(from: cloud)
        for name in ["assumed", "skipped"] { XCTAssertEqual(try String(contentsOfFile: home.workPath + "/conf/" + name, encoding: .utf8), "from the box\n", name) }
    }

    // MARK: - Nobody there

    /// The box is paid for by the minute, and stayed up for as long as the question did.
    func testAQuestionNobodyAnswersIsANoAfterTenMinutes() async throws {
        let scene = try MoveScene(), (cloud, place) = try await moved(scene)
        scene.mac.write(place, ".mcp.json", "{}")
        var start: Date?, hours = 0.0
        scene.agent.onAsk = { start = scene.clock }
        scene.agent.isAway = { [unowned scene] in start.map { scene.clock < $0 + hours * 3600 } ?? false }
        hours = 2
        await refused(scene, from: cloud, "nobody answered within 10 minutes", did: ["ask", "question gone", "save"])
        XCTAssertEqual(scene.held, 0, "and the box isn't held up any more")
        XCTAssertLessThan(scene.clock.timeIntervalSince(try XCTUnwrap(start)), 660)
        // Nine minutes are fine.
        hours = 0.15
        let home = try await scene.move(from: cloud)
        XCTAssertFalse(home.isCloud)
    }

    /// The same for what the copy asks in its own pane, such as whether to trust the folder.
    func testACopyThatWaitsForNobodyIsEndedAfterTenMinutes() async throws {
        let scene = try MoveScene()
        var hours = 2.0
        let start = { [unowned scene] in scene.agent.isAway = { [begun = scene.clock] in scene.clock < begun + hours * 3600 } }
        scene.agent.asksInItsPane = true
        scene.onStart = { start(); return false }
        await refused(scene, "waited 10 minutes for an answer")
        XCTAssertFalse(scene.box.isRunning(scene.tmux))
        XCTAssertEqual(scene.held, 0)
        scene.onStart = { true }
        let cloud = try await scene.move()
        scene.agent.reports = false
        scene.agent.onShow = { if $0 == "Starting it on this Mac" { start() } }
        await refused(scene, from: cloud, "waited 10 minutes for an answer", did: ["end", "relaunch local", "end", "relaunch cloud", "save"])
        XCTAssertEqual(scene.held, 0)
        hours = 0
    }

    // MARK: - How much a box may send

    func testTooMuchOrTooLittleRoomIsSaidBeforeAnythingIsFetched() async throws {
        let scene = try MoveScene(), usual = scene.limits, got = scene.mac.folder + "/got"
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, "large", String(repeating: "0123456789", count: 100_000))
        scene.ssh("touch '\(got)'; exec /bin/sh -c \"$last\"")
        scene.limits.zipped = 100
        await refused(scene, from: cloud, "zipped", "100 bytes home at most")
        scene.limits = usual
        scene.limits.unpacked = 1000
        await refused(scene, from: cloud, "unpacked", "1 KB home at most")
        scene.limits = usual
        scene.limits.room = { _ in 2_000_000 }
        await refused(scene, from: cloud, "this Mac has 2 MB free")
        XCTAssertFalse(FileManager.default.fileExists(atPath: got))
        scene.limits = usual
        _ = try await scene.move(from: cloud)
        XCTAssertTrue(FileManager.default.fileExists(atPath: got))
    }

    func testABoxThatSendsMoreThanItSaidIsCutOff() async throws {
        let scene = try MoveScene()
        let cloud = try await scene.move()
        scene.ssh("exec cat /dev/zero")
        let start = Date()
        await refused(scene, from: cloud, "more than it said")
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    /// 40 MB of zeros are 40 KB zipped.
    func testASmallParcelThatUnpacksToALotIsNotWrittenToTheDisk() throws {
        let git = try GitFixture(), inside = URL(fileURLWithPath: git.folder + "/in"), out = URL(fileURLWithPath: git.folder + "/out")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data(count: 40_000_000).write(to: inside.appendingPathComponent("zeros"))
        let parcel = try MoveArchive.pack(inside)
        XCTAssertLessThan(parcel.count, 100_000)
        XCTAssertThrowsError(try MoveArchive.unpack(parcel, into: out, limit: 1_000_000, entries: 2))
        // What it takes on the disk: tar gives the file its full length all the same.
        let written = try out.appendingPathComponent("zeros").resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
        XCTAssertLessThan(try XCTUnwrap(written), 12_000_000)
        try MoveArchive.unpack(parcel, into: URL(fileURLWithPath: git.folder + "/fits"), limit: 40_000_000, entries: 2)
        XCTAssertThrowsError(try MoveArchive.unpack(parcel, into: URL(fileURLWithPath: git.folder + "/many"), limit: 40_000_000, entries: 0), "more files than it said")
    }

    /// Each takes a kilobyte in the archive whatever is in it, which was more than Tako let through:
    /// such an agent could never come back.
    func testThousandsOfTinyFilesComeHome() async throws {
        let scene = try MoveScene()
        let cloud = try await scene.move(), history = "/file-history/\(MoveScene.id)"
        let there = URL(fileURLWithPath: scene.box.home.path + "/.claude" + history)
        try FileManager.default.createDirectory(at: there, withIntermediateDirectories: true)
        for number in 0..<12_000 { try Data("x".utf8).write(to: there.appendingPathComponent("\(number)@v1")) }
        scene.limits.entries = 12_000
        await refused(scene, from: cloud, "files, and Tako brings 12000 home at most")
        scene.limits.entries = MoveLimits().entries
        _ = try await scene.move(from: cloud)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scene.home.path + history).count, 12_000)
    }

    /// The box can say less than its commits hold, which git here knows.
    func testTheFolderItselfMustFitToo() async throws {
        let scene = try MoveScene()
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, "large", String(repeating: "0123456789", count: 500_000))
        scene.mac.git(place, "add", "-A")
        scene.mac.git(place, "commit", "-q", "-m", "large")
        scene.mac.git(place, "rm", "-q", "large")
        scene.limits.room = { _ in 3_000_000 }
        await refused(scene, from: cloud, "this Mac has 3 MB free")
    }

    /// The box says its folder takes nothing. 40 MB of zeros are a patch of 50 KB, and a file repeated
    /// forty times is one of a few hundred bytes.
    func testWhatThePatchesUnpackToIsMeasuredHere() async throws {
        let scene = try MoveScene(), noise = Data((0..<1_000_000).map { _ in UInt8.random(in: 0...255) })
        try noise.write(to: URL(fileURLWithPath: scene.folder + "/noise.bin"))
        scene.mac.git(scene.folder, "add", "noise.bin")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "noise")
        let (cloud, place) = try await moved(scene)
        scene.box.stub("awk", "case \"$*\" in *'$4'*) cat > /dev/null; echo 0;; *) exec /usr/bin/awk \"$@\";; esac")
        scene.limits.room = { _ in 12_000_000 }
        var repeated = Data()
        for _ in 0..<40 { repeated.append(noise) }
        for (name, large) in [("zeros.bin", Data(count: 40_000_000)), ("noise.bin", repeated)] {
            try large.write(to: URL(fileURLWithPath: place + "/" + name))
            await refused(scene, from: cloud, "this Mac has 12 MB free")
            scene.limits.room = { _ in 1_000_000_000 }
            scene.limits.unpacked = 30_000_000
            await refused(scene, from: cloud, "30 MB home at most")
            // Only staged, and gone from the folder.
            scene.mac.git(place, "add", name)
            try FileManager.default.removeItem(atPath: place + "/" + name)
            await refused(scene, from: cloud, "30 MB home at most")
            scene.limits = MoveLimits(spare: 0, room: { _ in 12_000_000 })
            scene.mac.git(place, "reset", "-q", "--hard")
        }
        scene.limits.room = { _ in 1_000_000_000 }
        try repeated.write(to: URL(fileURLWithPath: place + "/noise.bin"))
        let here = try await scene.move(from: cloud)
        XCTAssertEqual(FileManager.default.contents(atPath: here.workPath + "/noise.bin"), repeated)
    }

    func testAPatchTakoCantMeasureIsRefused() throws {
        let git = try GitFixture(), file = URL(fileURLWithPath: git.folder + "/patch")
        func size(_ text: String) throws -> Int {
            try Data(text.utf8).write(to: file)
            return try MovePatch.size(file, limit: 1000)
        }
        let text = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-literal 5000\n+copy from y\n"
        XCTAssertEqual(try size(text), text.utf8.count + 4096)
        let binary = "diff --git a/x b/x\nGIT binary patch\nliteral 900\nzabc\n\nliteral 800\nzabc\n"
        XCTAssertEqual(try size(binary), binary.utf8.count + 4096 + 900)
        // An empty file, one whose mode changed, a line without its end, one of the text that looks like a header.
        let more = """
        diff --git a/e b/e
        new file mode 100644
        index 0000000..e69de29
        diff --git a/m b/m
        old mode 100644
        new mode 100755
        diff --git a/t b/t
        index 1..2 100644
        --- a/t
        +++ b/t
        @@ -1,3 +1,3 @@ func x() {
         a

        --- old
        +++ new
        \\ No newline at end of file
        @@ -9 +9,0 @@
        -diff --git a/z b/z
        diff --git a/x b/x
        index 1..2

        """
        XCTAssertEqual(try size(more), more.utf8.count + 4 * 4096)
        let plain = "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n"
        for bad in [plain, "Index: x\n" + plain, text + plain, text + "words\n", text.replacingOccurrences(of: "-1 +1", with: "-1 +1,2"), binary + "\n" + plain,
                    text.replacingOccurrences(of: "@@ -1 +1 @@", with: "@@ -1 +0,0 @@"), "diff --git a/x b/x\nsimilarity index 100%\ncopy from y\ncopy to x\n",
                    "diff --git a/x b/x\n--- a/x\n+++ b/x\n", text.replacingOccurrences(of: "-1 +1", with: "-1 +99999999999999999999"), "\n" + text] {
            XCTAssertThrowsError(try size(bad), bad)
        }
        for bad in ["literal +5", "literal -5", "literal  5", "literal 5x", "literal 99999999999999999999", "literal 1001", "delta 4\nzzz", "delta 4",
                    "copy from a", "rename from a"] {
            XCTAssertThrowsError(try size("diff --git a/x b/x\nGIT binary patch\n\(bad)\n"), bad)
        }
        XCTAssertThrowsError(try size("GIT binary patch\nliteral 600\nz\nGIT binary patch\nliteral 600\nz\n"), "together")
    }

    /// `ident` writes 47 bytes for four, and UTF-32 four for one. The box says its folder takes nothing.
    func testWhatGitMakesOfTheFilesIsMeasured() async throws {
        for attributes in ["ids.txt ident working-tree-encoding=UTF-32LE\n", "ids.txt ident\n", "ids.txt working-tree-encoding=UTF-32LE\n"] {
            for isCommitted in [true, false] {
                let scene = try MoveScene()
                let (cloud, place) = try await moved(scene)
                scene.box.stub("awk", "case \"$*\" in *'$4'*) cat > /dev/null; echo 0;; *) exec /usr/bin/awk \"$@\";; esac")
                scene.mac.write(place, "ids.txt", String(repeating: "$Id$\n", count: 200_000))
                scene.mac.git(place, "add", "ids.txt")
                scene.mac.write(place, ".gitattributes", attributes)
                scene.mac.git(place, "add", ".gitattributes")
                // As the folder has them.
                try FileManager.default.removeItem(atPath: place + "/ids.txt")
                scene.mac.git(place, "checkout", "--", "ids.txt")
                if isCommitted { scene.mac.git(place, "commit", "-q", "-m", "ids") }
                scene.limits.room = { _ in 3_500_000 }
                await refused(scene, from: cloud, "this Mac has 3.5 MB free")
                scene.limits.room = { _ in 1_000_000_000 }
                let home = try await scene.move(from: cloud)
                XCTAssertEqual(FileManager.default.contents(atPath: home.workPath + "/ids.txt"), FileManager.default.contents(atPath: place + "/ids.txt"), attributes)
            }
        }
        let scene = try MoveScene()
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, "sub/.GitAttributes", "* ident\n")
        await refused(scene, from: cloud, "sub/.GitAttributes can't be told from .gitattributes")
    }

    /// This Mac may have a part of the project only.
    func testChangesOutsideASparseCheckoutComeHome() async throws {
        let scene = try MoveScene()
        for name in ["in/a", "out/a", "out/b"] { scene.mac.write(scene.folder, name, "one\n") }
        scene.mac.git(scene.folder, "add", "-A")
        scene.mac.git(scene.folder, "commit", "-q", "-m", "parts")
        let (cloud, place) = try await moved(scene)
        scene.mac.git(scene.root, "sparse-checkout", "set", "in")
        scene.mac.write(place, "out/a", "two\n")
        scene.mac.write(place, "out/new", "three\n")
        scene.mac.write(place, "in/a", "four\n")
        let home = try await scene.move(from: cloud).workPath
        for (name, text) in [("out/a", "two\n"), ("out/new", "three\n"), ("in/a", "four\n")] { XCTAssertEqual(try? String(contentsOfFile: home + "/" + name, encoding: .utf8), text, name) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/out/b"), "as in the project's own folder")
        XCTAssertEqual(scene.mac.git(home, "status", "--porcelain").split(separator: "\n").count, 3)
    }

    func testWhatCantBeTakenAwayHereIsSaid() async throws {
        let scene = try MoveScene()
        scene.mac.write(scene.folder, ".claude/settings.json", "{}\n")
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, ".claude/settings.json", "{\"model\": \"x\"}\n")
        scene.agent.allows = false
        var stuck = ""
        scene.agent.onAsk = { [unowned scene] in
            stuck = scene.root + "/.git/tako-landing/" + (scene.current?.record.new?.worktreeName ?? "")
            try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck + "/.claude")
        }
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuck + "/.claude")
        XCTAssertEqual(scene.current?.left?.contains("couldn't take away what had arrived here: \(abbreviateHome(stuck))"), true, scene.current?.left ?? "-")
    }

    /// Ten folders in each of nine levels, all the same one: a billion files in ten small objects.
    func testAFolderThatNeverEndsIsntReadToItsEnd() throws {
        let git = try GitFixture()
        git.write(git.root, "leaf", "x")
        git.git(git.root, "add", "leaf")
        var tree = git.git(git.root, "write-tree")
        for _ in 0..<9 {
            let list = git.folder + "/list"
            try (0..<10).map { "040000 tree \(tree)\td\($0)\n" }.joined().write(toFile: list, atomically: true, encoding: .utf8)
            tree = try MoveGit.line(["mktree"], at: git.root, input: Data(contentsOf: URL(fileURLWithPath: list)), or: "mktree")
        }
        let commit = git.git(git.root, "commit-tree", "-m", "all", tree), start = Date()
        XCTAssertNil(try MoveMeasure.files(of: commit, at: git.root, most: 50_000_000))
        XCTAssertThrowsError(try MoveMeasure.files(of: String(repeating: "0", count: 40), at: git.root, most: 50_000_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    // MARK: - Nothing stays on the box

    func testTheParcelIsGoneFromTheBoxAfterEveryMove() async throws {
        let scene = try MoveScene()
        let cloud = try await scene.move()
        XCTAssertEqual(scene.parcels(), [])
        scene.agent.reports = false
        do { _ = try await scene.move(from: cloud); XCTFail("it moved") } catch {}
        XCTAssertEqual(scene.parcels(), [], "also after one that failed")
        scene.agent.reports = true
        _ = try await scene.move(from: cloud)
        XCTAssertEqual(scene.parcels(), [])
    }

    /// Tako ended with the conversation on its way: the next launch takes it off the box.
    func testAParcelThatACrashLeftIsTakenAway() async throws {
        let scene = try MoveScene()
        let folder = scene.box.home.path + "/.tako/moves/" + scene.tmux
        _ = try await scene.move(crashAt: .sending, allowsCrash: true)
        let record = try XCTUnwrap(scene.journal.unfinished().records.first)
        XCTAssertTrue(record.leavesCopyOnBox)
        _ = try await scene.boxes.ensureRunning(scene.project, .start)
        scene.mac.write(folder, "parcel", "a conversation")
        await scene.moves?.end(record.session, on: record.project)
        XCTAssertEqual(scene.parcels(), [])

        // One that lies on a box that was stopped goes with the next start of the agent there.
        scene.mac.write(folder, "parcel", "a conversation")
        scene.afterFill = { _ in scene.mac.write(folder + "/x", "old", "a conversation") }
        _ = try await scene.move()
        XCTAssertEqual(scene.parcels(), [])
    }

    // MARK: - What a crash leaves

    /// Runs a move to the box that Tako doesn't live to finish, and returns its record and folder there.
    private func cutOff(_ scene: MoveScene, _ body: () async throws -> LaunchSpec) async throws -> (MoveRecord, String) {
        do { _ = try await body(); XCTFail("no crash") } catch { XCTAssertTrue(error is CloudMove.Crash, "\(error)") }
        let record = try XCTUnwrap(scene.journal.unfinished().records.first)
        return (record, scene.onBox(try XCTUnwrap(record.new)))
    }

    private func branches(_ scene: MoveScene, at root: String) -> [String] {
        scene.mac.git(root, "for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads").split(separator: "\n").map(String.init)
    }

    /// The worktree, the branch and the transcript stayed on the box for good, and nobody was told.
    func testWhatACrashLeftOnTheBoxIsTakenAway() async throws {
        for (when, step) in [("filled", nil), ("half filled", nil), ("starting", MoveRecord.Step.starting)] as [(String, MoveRecord.Step?)] {
            let scene = try MoveScene()
            try scene.makeWork()
            if step == nil {
                scene.afterFill = { folder in
                    if when == "half filled" { scene.mac.git(folder, "reset", "-q", "--hard"); scene.mac.git(folder, "clean", "-qfd") }
                    throw CloudMove.Crash()
                }
            }
            let (record, folder) = try await cutOff(scene) { try await scene.move(crashAt: step) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder), when)
            XCTAssertEqual(scene.boxTalks().count, step == nil ? 0 : 1, when)
            let gone = await scene.moves?.takeBack(record)
            XCTAssertEqual(gone, .nothing, when)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder), when)
            XCTAssertFalse(branches(scene, at: scene.scene.clone).contains(record.new?.worktreeBranch ?? ""), when)
            XCTAssertEqual(scene.boxTalks(), [], when)
            let again = await scene.moves?.takeBack(record)
            XCTAssertEqual(again, .nothing, "\(when): the next launch may find the record again")
            XCTAssertTrue(FileManager.default.fileExists(atPath: scene.folder + "/edited"), "the agent's own folder")
        }
    }

    func testWorkDoneInTheCopyOnTheBoxStays() async throws {
        let ways: [(String, (MoveScene, String, LaunchSpec) throws -> Void)] = [
            ("a file", { scene, folder, _ in scene.mac.write(folder, "mine", "x\n") }),
            ("a commit", { scene, folder, _ in scene.mac.commit(folder, "three") }),
            ("a turn", { scene, _, new in try "more\n".write(toFile: scene.boxTalk(new), atomically: true, encoding: .utf8) }),
            ("another branch", { scene, folder, _ in scene.mac.git(folder, "switch", "-q", "-c", "elsewhere") }),
            ("a helper's folder", { scene, folder, _ in
                scene.mac.git(folder, "worktree", "add", "-q", "-b", "helper", folder + "/helper")
                scene.mac.write(folder, "helper/mine", "x\n")
            }),
            ("only staged", { scene, folder, _ in
                let now = try String(contentsOfFile: folder + "/a.txt", encoding: .utf8)
                scene.mac.write(folder, "a.txt", "staged here\n")
                scene.mac.git(folder, "add", "a.txt")
                scene.mac.write(folder, "a.txt", now)
            }),
            ("an edit git is told to ignore", { scene, folder, _ in
                scene.mac.git(folder, "reset", "-q", "--hard")
                scene.mac.git(folder, "clean", "-qfd")
                scene.mac.git(folder, "update-index", "--assume-unchanged", "a.txt")
                scene.mac.write(folder, "a.txt", "mine\n")
            }),
        ]
        for (what, work) in ways {
            let scene = try MoveScene()
            scene.mac.write(scene.folder, "sent", "not committed\n")
            let (record, folder) = try await cutOff(scene) { try await scene.move(crashAt: .starting) }
            try work(scene, folder, try XCTUnwrap(record.new))
            let gone = await scene.moves?.takeBack(record)
            XCTAssertEqual(gone, .work, what)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder), what)
            XCTAssertEqual(scene.boxTalks().count, 1, what)
        }
    }

    func testNoBoxStartsToBeCleanedUp() async throws {
        let scene = try MoveScene()
        let (record, folder) = try await cutOff(scene) { try await scene.move(crashAt: .starting) }
        try await scene.boxes.stop(scene.project)
        let starts = scene.boat.count("resume")
        let gone = await scene.moves?.takeBack(record)
        XCTAssertEqual(gone, .unknown, "so the card names it")
        XCTAssertEqual(scene.journal.leftBehind(), [record])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
        XCTAssertEqual(scene.boat.count("resume"), starts)
    }

    /// Here it is named and never deleted: the box may be gone, and then it is all there is.
    func testWhatACrashLeftHereIsNamed() async throws {
        for step in [MoveRecord.Step.sending, .starting] {
            let scene = try MoveScene()
            let cloud = try await scene.move(), there = scene.onBox(cloud)
            scene.agent.spec = cloud
            scene.mac.git(there, "branch", "side")
            scene.mac.git(there, "switch", "-q", "side")
            scene.mac.commit(there, "on the side")
            scene.mac.git(there, "switch", "-q", cloud.worktreeBranch ?? "")
            let (record, _) = try await cutOff(scene) { try await scene.move(from: cloud, crashAt: step, time: step == .sending ? 2 : 1) }
            let new = try XCTUnwrap(record.new, "known before anything is put here")
            XCTAssertEqual(record.copied?.others.keys.sorted(), ["side"])
            XCTAssertTrue(record.home.isCloud)
            guard step == .starting else { XCTAssertNil(record.leftHere(), "nothing is here yet"); continue }
            let left = try XCTUnwrap(record.leftHere())
            for name in [abbreviateHome(new.workPath), "branch \(new.worktreeBranch ?? "-")", "branch side"] { XCTAssertTrue(left.contains(name), "\(name) in \(left)") }
            XCTAssertTrue(record.afterCrash(left: left).contains("goes on in the cloud, where it was. What had arrived here is a copy: the folder"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: new.workPath))
        }
    }

    // MARK: - What the user said yes to

    func testAYesHoldsForTenMinutesAndForItsPrice() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        func cost(_ runs: Bool, _ dollars: Double) -> CloudStart {
            CloudStart(project: "p", root: "/p", isSetting: true, boxRuns: runs, dollarsPerHour: dollars, limit: 3, left: 2)
        }
        let yes = MoveYes(cost: cost(true, 0.1), at: start, placed: start)
        XCTAssertNil(yes.lapsed(for: cost(true, 0.1), now: start + 599))
        XCTAssertNotNil(yes.lapsed(for: cost(true, 0.1), now: start + 600))
        XCTAssertNotNil(yes.lapsed(for: cost(true, 0.1), now: start - 5), "a clock that was set back proves nothing")
        XCTAssertNotNil(yes.lapsed(for: cost(false, 0.1), now: start + 5), "it would have to be started now")
        XCTAssertNotNil(yes.lapsed(for: cost(true, 0.2), now: start + 5))
        XCTAssertNil(yes.lapsed(for: cost(true, 0.05), now: start + 5))
        XCTAssertNil(MoveYes(cost: cost(false, 0.1), at: start, placed: start).lapsed(for: cost(true, 0.1), now: start + 5))
        XCTAssertTrue(yes.holdsPlace(now: start + 599))
        XCTAssertFalse(yes.holdsPlace(now: start + 601))
    }

    /// The turn ended long after the yes, and the box that was free then is full now.
    func testAMoveGoesToTheBoxOfTheSecondYes() async throws {
        let scene = try MoveScene()
        scene.agent.settles = [{ project in
            XCTAssertEqual(scene.agent.did, ["settle"], "before anything is packed or a box is up")
            var project = project
            project.box = 2
            return MoveSettled(project: project, asked: true)
        }]
        scene.agent.onRest = { if $0 == 3 { scene.agent.did.append("rests again") } }
        let cloud = try await scene.move()
        XCTAssertEqual(cloud.cloudBox.map(CloudProject.number(of:)), 2)
        XCTAssertEqual(Array(scene.agent.did.prefix(2)), ["settle", "rests again"], "it may have been given something to do meanwhile")
    }

    func testANoTheSecondTimeStartsNothing() async throws {
        let scene = try MoveScene()
        scene.agent.settles = [{ _ in throw MoveFailure("no", isCancel: true) }]
        do { _ = try await scene.move(); XCTFail("it moved") } catch {}
        XCTAssertEqual(scene.agent.did, ["settle", "save"])
        XCTAssertEqual(scene.boat.calls, [])
    }
}
