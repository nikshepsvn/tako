import Foundation
import XCTest
@testable import Tako

/// What an agent has besides its commits and changes: each of it arrives, or is refused by name.
@MainActor
final class MoveHomeTests: XCTestCase {
    private func refused(_ scene: MoveScene, from: LaunchSpec? = nil, _ parts: String..., file: StaticString = #filePath, line: UInt = #line) async {
        scene.agent.did = []
        do {
            _ = try await scene.move(from: from)
            XCTFail("it moved", file: file, line: line)
        } catch { for part in parts { XCTAssertTrue("\(error)".contains(part), "\(error)", file: file, line: line) } }
        XCTAssertEqual(scene.agent.did, ["save"], "it goes on where it was", file: file, line: line)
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
    }

    /// Git sends a pointer in their place, to contents that only this side has.
    func testFilesInLfsAreRefusedAlsoOnceCommitted() async throws {
        let here = try MoveScene()
        here.mac.commit(here.folder, ".gitattributes", "*.psd filter=lfs\n")
        here.mac.commit(here.folder, "art.psd")
        await refused(here, "art.psd goes through a git filter")

        let scene = try MoveScene()
        scene.mac.commit(scene.folder, ".gitattributes", "*.psd filter=lfs\n")
        let (cloud, place) = try await moved(scene)
        scene.mac.write(place, "art.psd", "x\n")
        await refused(scene, from: cloud, "art.psd goes through a git filter")
        scene.mac.commit(place, "art.psd")
        await refused(scene, from: cloud, "art.psd goes through a git filter")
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
}
