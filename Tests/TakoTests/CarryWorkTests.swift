import Foundation
import XCTest
@testable import Tako

/// This Mac's unpushed work on its way to a new agent's branch on the box: all of it or none, the
/// same to the byte, and nothing changed on either side that wasn't Tako's to change.
@MainActor
final class CarryWorkTests: XCTestCase {
    private func files(_ root: String) -> [String: String] {
        var found: [String: String] = [:]
        for case let path as String in FileManager.default.enumerator(atPath: root) ?? .init() {
            let full = root + "/" + path
            guard path != ".git", !path.hasPrefix(".git/"), let attributes = try? FileManager.default.attributesOfItem(atPath: full) else { continue }
            switch attributes[.type] as? FileAttributeType {
            case .typeSymbolicLink?: found[path] = "-> " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "")
            case .typeRegular?:
                let runs = ((attributes[.posixPermissions] as? Int) ?? 0) & 0o100 != 0
                found[path] = (runs ? "x " : "") + CarryParcel.hex(FileManager.default.contents(atPath: full) ?? Data())
            default: break
            }
        }
        return found
    }

    /// Every file under .git, by content.
    private func repository(_ root: String) -> [String: String] { files(root + "/.git") }

    private func work(_ scene: CarryScene, base: String? = "main", limits: LocalWork.Limits = .init()) throws -> LocalWork {
        guard case .work(let work) = LocalWork.pack(scene.root, base: base, limits: limits) else {
            throw BoxError.command("\(LocalWork.pack(scene.root, base: base, limits: limits))")
        }
        return work
    }

    // MARK: - Round trip

    func testEveryKindOfChangeArrivesAndTheMacsRepositoryStaysAsItWas() async throws {
        let scene = try CarryScene()
        let mac = scene.mac, root = scene.root
        for name in ["edited", "staged", "both", "deleted", "renamed", "script", "latin", "becomes-folder"] { mac.write(root, name, name + "\n") }
        try Data((0..<4000).map { UInt8($0 % 251) }).write(to: URL(fileURLWithPath: root + "/binary"))
        mac.git(root, "add", "-A")
        mac.git(root, "commit", "-q", "-m", "base")
        mac.git(root, "push", "-q", "origin", "main")
        mac.git(root, "checkout", "-q", "-b", "feature")
        mac.commit(root, "committed one")
        mac.commit(root, "committed two")

        mac.write(root, "edited", "changed, not staged\n")
        mac.write(root, "staged", "changed and staged\n")
        mac.write(root, "both", "staged\n")
        mac.git(root, "add", "staged", "both")
        mac.write(root, "both", "and changed again")
        try FileManager.default.removeItem(atPath: root + "/deleted")
        mac.git(root, "mv", "renamed", "sub dir")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/script")
        try Data((0..<5000).map { UInt8($0 % 249) }).write(to: URL(fileURLWithPath: root + "/binary"))
        try Data([0x63, 0x61, 0x66, 0xE9, 0x0D, 0x0A]).write(to: URL(fileURLWithPath: root + "/latin"))
        try FileManager.default.removeItem(atPath: root + "/becomes-folder")
        mac.write(root, "becomes-folder/inside", "x\n")
        mac.write(root, "new/\u{fc}ml\u{e4}ut 'quoted' \"file\"", "new\n")
        mac.write(root, "empty", "")
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: "new")
        mac.write(root, "node_modules/ignored", "x\n")
        let before = repository(root)

        try await scene.start(scene.plan("one", base: "feature"))
        XCTAssertEqual(repository(root), before, "nothing in .git changed: no index, object, ref or log")
        let place = scene.place("one")
        XCTAssertEqual(mac.git(place, "rev-parse", "HEAD"), mac.git(root, "rev-parse", "HEAD"))
        XCTAssertEqual(mac.git(place, "rev-parse", "--abbrev-ref", "HEAD"), "ht/one", "on the agent's own branch")
        XCTAssertEqual(files(place), files(root).filter { !$0.key.hasPrefix("node_modules") })
        XCTAssertEqual(mac.git(place, "diff", "--cached", "--name-only"), "", "uncommitted, as here")
        XCTAssertEqual(mac.git(scene.clone, "for-each-ref", "refs/tako"), "")
        XCTAssertTrue(scene.notes.contains { $0.hasPrefix("The agent starts from this Mac's branch feature, with 2 unpushed commits, ") }, "\(scene.notes)")
        XCTAssertFalse(scene.notes.contains { $0.contains("isn't on GitHub") }, "\(scene.notes)")
    }

    func testNothingLocalSendsNothing() async throws {
        let scene = try CarryScene()
        XCTAssertEqual(LocalWork.pack(scene.root, base: "main"), .nothing(leftOut: []))
        XCTAssertEqual(LocalWork.pack(scene.root, base: nil), .nothing(leftOut: []))
        try await scene.start(scene.plan("one"))
        XCTAssertEqual(scene.box.calls.count, 1)
        XCTAssertEqual(scene.notes, [])
    }

    /// A branch GitHub has under another name only, or not at all, with nothing else to send.
    func testABranchWithoutWorkOfItsOwnIsStillWhereTheAgentStarts() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "b.txt")
        scene.mac.git(scene.root, "push", "-q", "origin", "main")
        scene.mac.git(scene.root, "checkout", "-q", "-b", "older", "HEAD~1")
        let packed = try work(scene, base: "older")
        XCTAssertNil(packed.bundle)
        try await scene.start(scene.plan("one", base: "older"))
        XCTAssertEqual(scene.mac.git(scene.place("one"), "rev-parse", "HEAD"), scene.mac.git(scene.root, "rev-parse", "HEAD"))
    }

    /// An agent asked for in a linked worktree gets that worktree's work, not the main checkout's.
    func testTheWorkIsTakenFromTheCheckoutTheAgentWasStartedIn() throws {
        let scene = try CarryScene()
        let linked = scene.mac.worktree("linked", branch: "topic")
        scene.mac.write(linked, "topic.txt", "x\n")
        XCTAssertEqual(LocalWork.source(root: scene.root, base: "topic"), linked)
        XCTAssertEqual(LocalWork.source(root: scene.root, base: "main"), scene.root)
        XCTAssertEqual(LocalWork.source(root: scene.root, base: nil), scene.root)
        XCTAssertEqual(LocalWork.source(root: linked, base: nil), linked)
        guard case .work(let packed) = LocalWork.pack(linked, base: "topic") else { return XCTFail("no work") }
        XCTAssertEqual(packed.added, 1)
        XCTAssertEqual(packed.branch, "topic")
    }

    // MARK: - What stays on this Mac

    func testSecretsBigFilesAndOtherRepositoriesStayAndAreNamed() async throws {
        let scene = try CarryScene()
        let token = "ghp_" + String(repeating: "a1B2", count: 9)
        scene.mac.commit(scene.root, "config.ts", "export const fixture = '\(token)'\nexport const a = 1\n")
        scene.mac.commit(scene.root, "client.ts", "export const a = 1\n")
        scene.mac.git(scene.root, "push", "-q", "origin", "main")
        // GitHub has this token already; the other file gains one.
        scene.mac.write(scene.root, "config.ts", "export const fixture = '\(token)'\nexport const a = 2\n")
        scene.mac.write(scene.root, "client.ts", "export const a = 1\nconst t = '\(token)'\n")
        scene.mac.write(scene.root, "server.pem", "x\n")
        scene.mac.write(scene.root, "fine.ts", "function login(token: String, password: string) { return secret_key_for(token) }\n")
        scene.mac.write(scene.root, "big.bin", String(repeating: "x", count: 5_000_001))
        let nested = scene.root + "/nested"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        scene.mac.git(nested, "init", "-q")

        try await scene.start(scene.plan("one"))
        XCTAssertEqual(scene.onBox("config.ts", in: "one")?.contains("a = 2"), true)
        XCTAssertEqual(scene.onBox("client.ts", in: "one"), "export const a = 1\n", "GitHub's version")
        XCTAssertNotNil(scene.onBox("fine.ts", in: "one"))
        for path in ["server.pem", "big.bin", "nested"] { XCTAssertFalse(FileManager.default.fileExists(atPath: scene.place("one") + "/" + path), path) }
        let note = try XCTUnwrap(scene.notes.first { $0.hasPrefix("Left on this Mac") })
        for part in ["server.pem (key file)", "client.ts (holds a GitHub or GitLab token)", "big.bin (over 5 MB)", "nested/ (a repository of its own)"] {
            XCTAssertTrue(note.contains(part), note)
        }
        XCTAssertFalse(note.contains(token))
    }

    func testCommitsThatHoldASecretOrAreTooBigStayWhole() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "key.txt", "-----BEGIN RSA PRIVATE KEY-----\nabc\n")
        scene.mac.commit(scene.root, "key.txt", "gone again\n")
        XCTAssertEqual(LocalWork.pack(scene.root, base: "main"), .refused("an unpushed commit holds a private key in key.txt"))
        try await scene.start(scene.plan("one"))
        XCTAssertNil(scene.onBox("key.txt", in: "one"))
        XCTAssertTrue(scene.notes.contains { $0.contains("can't go to the box: an unpushed commit holds a private key") }, "\(scene.notes)")

        let big = try CarryScene()
        big.mac.commit(big.root, "a", (0..<20_000).map { "\($0 &* 7919)" }.joined(separator: "\n"))
        var limits = LocalWork.Limits()
        limits.total = 20_000
        guard case .refused(let why, _) = LocalWork.pack(big.root, base: "main", limits: limits) else { return XCTFail("sent anyway") }
        XCTAssertTrue(why.contains("over the 20 KB Tako sends"), why)
    }

    func testAMergeInProgressIsNotSent() throws {
        let scene = try CarryScene()
        scene.mac.git(scene.root, "checkout", "-q", "-b", "side")
        scene.mac.commit(scene.root, "a.txt", "side\n")
        scene.mac.git(scene.root, "checkout", "-q", "main")
        scene.mac.commit(scene.root, "a.txt", "main\n")
        _ = gitResult(["-C", scene.root, "merge", "side"])
        XCTAssertEqual(LocalWork.pack(scene.root, base: "main"), .refused("a merge or rebase is in progress on this Mac"))
    }

    // MARK: - What the box has is safe

    func testWorkOnTheBoxIsNeverReplaced() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "mine.txt")
        try await scene.start(scene.plan("one"))
        scene.mac.write(scene.place("one"), "agent.txt", "x\n")
        scene.box.endAgents()
        // The same start asked for again, say because its answer was lost.
        try await scene.start(scene.plan("one"))
        XCTAssertNotNil(scene.onBox("agent.txt", in: "one"))

        let place = scene.place("two")
        scene.mac.git(scene.clone, "worktree", "add", "-q", "-b", "ht/two", place)
        scene.mac.write(place, "theirs.txt", "x\n")
        try await scene.start(scene.plan("two"))
        XCTAssertNil(scene.onBox("mine.txt", in: "two"))
        XCTAssertNotNil(scene.onBox("theirs.txt", in: "two"))
        XCTAssertTrue(scene.notes.contains { $0.contains("already holds work") }, "\(scene.notes)")
    }

    func testTheSharedCloneTakesItOnlyWithNobodyInIt() async throws {
        let scene = try CarryScene()
        scene.mac.git(scene.root, "checkout", "-q", "-b", "feature")
        scene.mac.commit(scene.root, "mine.txt")
        try await scene.start(scene.plan("one", ownWorktree: false))
        XCTAssertNotNil(scene.onBox("mine.txt"))
        XCTAssertEqual(scene.mac.git(scene.clone, "rev-parse", "--abbrev-ref", "HEAD"), "feature")

        let shared = try CarryScene()
        try await shared.start(shared.plan("one", ownWorktree: false))
        shared.mac.commit(shared.root, "mine.txt")
        try await shared.start(shared.plan("two", ownWorktree: false))
        XCTAssertNil(shared.onBox("mine.txt"))
        XCTAssertTrue(shared.notes.contains { $0.contains("other agents may be using the same folder") }, "\(shared.notes)")
    }

    /// The proof is git's own id of the result: anything else is undone.
    func testAResultThatIsNotWhatTheMacHasIsUndone() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "mine.txt")
        scene.mac.write(scene.root, "loose.txt", "x\n")
        let good = try work(scene)
        var wrongTree = good, wrongDiff = good
        wrongTree.tree = String(repeating: "1", count: 40)
        wrongDiff.diff = Data("diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-not there\n+x\n".utf8)
        for (index, bad) in [wrongTree, wrongDiff].enumerated() {
            let plan = scene.plan("bad\(index)")
            let token = try await CarryUpload(provider: scene.box, boxID: "bx").send(bad.parcel, session: plan.tmuxSession)
            let env = BoxBootstrap.environment(for: plan, secrets: [:]).merging(BoxCarry.environment([token])) { $1 }
            let result = try await scene.box.run("bx", command: BoxBootstrap.script, env: env, stdin: "", timeoutSeconds: 60)
            XCTAssertTrue(BoxBootstrap.said("created", in: result.stdout), "the agent starts all the same: \(result)")
            XCTAssertFalse(BoxBootstrap.said("carried-work", in: result.stdout))
            XCTAssertEqual(BoxBootstrap.notes(in: result.stdout).filter { $0.contains("isn't on the box") }.count, 1, result.stdout)
            let place = scene.place("bad\(index)")
            XCTAssertEqual(scene.mac.git(place, "status", "--porcelain"), "")
            XCTAssertEqual(scene.mac.git(place, "rev-parse", "HEAD"), scene.mac.git(scene.root, "rev-parse", "origin/main"))
        }
    }

    /// Work on a commit that nobody can give the box: the agent would have other code than this Mac.
    func testWorkOnACommitTheBoxCannotGetStartsNoAgent() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "mine.txt")
        var lacking = try work(scene)
        lacking.needs = [String(repeating: "2", count: 40)]
        let plan = scene.plan("one")
        func start(_ work: LocalWork) async throws -> BoxCommandResult {
            let token = try await CarryUpload(provider: scene.box, boxID: "bx").send(work.parcel, session: plan.tmuxSession)
            let env = BoxBootstrap.environment(for: plan, secrets: [:]).merging(BoxCarry.environment([token])) { $1 }
            return try await scene.box.run("bx", command: BoxBootstrap.script, env: env, stdin: "", timeoutSeconds: 60)
        }
        let refused = try await start(lacking)
        XCTAssertFalse(refused.succeeded)
        XCTAssertTrue(refused.stderr.contains("its work builds on commit 22222222, which the box doesn't have and couldn't get from GitHub"), refused.stderr)
        XCTAssertFalse(BoxBootstrap.said("created", in: refused.stdout))
        XCTAssertTrue(BoxBootstrap.said("box-ready", in: refused.stdout), "the others' setup is fine")
        // The next try has everything, and is not held up by the first.
        let next = try await start(try work(scene))
        XCTAssertTrue(BoxBootstrap.said("carried-work", in: next.stdout), "\(next)")
        XCTAssertNotNil(scene.onBox("mine.txt", in: "one"))
    }

    func testAParcelThatArrivesDamagedIsNotUsed() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "mine.txt")
        let plan = scene.plan("one")
        let token = try await CarryUpload(provider: scene.box, boxID: "bx").send(try work(scene).parcel, session: plan.tmuxSession)
        let part = scene.box.shm.appendingPathComponent("tako-carry/tako-one/work/part.1")
        try (Data(contentsOf: part) + Data([1])).write(to: part)
        let env = BoxBootstrap.environment(for: plan, secrets: [:]).merging(BoxCarry.environment([token])) { $1 }
        let result = try await scene.box.run("bx", command: BoxBootstrap.script, env: env, stdin: "", timeoutSeconds: 60)
        XCTAssertTrue(BoxBootstrap.notes(in: result.stdout).contains { $0.contains("arrived incomplete") }, result.stdout)
        XCTAssertNil(scene.onBox("mine.txt", in: "one"))
    }

    /// boat takes 5 MB of standard input a command.
    func testAFewMegabytesGoInPartsThatFit() async throws {
        let scene = try CarryScene()
        var seed: UInt64 = 7
        let noise = Data((0..<4_800_000).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) })
        try noise.write(to: URL(fileURLWithPath: scene.root + "/noise"))
        try await scene.start(scene.plan("one"))
        XCTAssertEqual(FileManager.default.contents(atPath: scene.place("one") + "/noise"), noise)
        let sizes = scene.box.calls.compactMap { $0.stdin?.utf8.count }
        XCTAssertTrue(sizes.count > 3, "\(sizes)")
        XCTAssertTrue(sizes.allSatisfy { $0 < 5_000_000 }, "\(sizes)")
    }

    /// Whoever starts a cloud agent for the user is told in the reply, to push first.
    func testTheReplyToAStartNamesTheWorkThatStaysBehind() throws {
        let scene = try CarryScene()
        XCTAssertNil(LocalState.reply(folder: scene.root), "nothing stays, so nothing is said")
        let linked = scene.mac.worktree("linked", branch: "topic")
        scene.mac.commit(linked, "mine.txt")
        scene.mac.write(linked, "new.txt", "x\n")
        XCTAssertEqual(LocalState.reply(folder: linked), "It starts from what is on GitHub, without this Mac's 1 unpushed commit, 1 new file "
            + "on branch topic: if it needs them, commit and push, then tell it to fetch.")
        XCTAssertNil(LocalState.reply(folder: scene.root), "another checkout's work isn't this one's")
        XCTAssertEqual(LocalState.reply(folder: linked, isFromBox: true)?.contains("push what it needs from your work"), true)
        XCTAssertEqual(LocalState.reply(folder: scene.mac.folder + "/missing")?.contains("couldn't read"), true)
    }

    /// Only the user's own starts send work that isn't pushed.
    func testAnAgentSomebodyElseStartedGetsNoUncommittedWork() async throws {
        let scene = try CarryScene()
        scene.mac.commit(scene.root, "mine.txt")
        try await scene.start(scene.plan("one"), attended: false)
        XCTAssertNil(scene.onBox("mine.txt", in: "one"))
    }
}
