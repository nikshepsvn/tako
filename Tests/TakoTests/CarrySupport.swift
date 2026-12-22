import Foundation
import XCTest
@testable import Tako

/// A cloud box played by this Mac: a home and a RAM folder of its own, the real git, and commands
/// run for real under /bin/sh. It keeps everything that boat would keep or show of them.
final class LocalBox: BoxProvider, @unchecked Sendable {
    struct Call { var command: String; var env: [String: String]; var stdin: String? }

    let root: URL
    var home: URL { home(of: "bx") }
    var shm: URL { shm(of: "bx") }
    /// Each box id has a disk and RAM of its own.
    func home(of id: String) -> URL { root.appendingPathComponent("home-" + id) }
    func shm(of id: String) -> URL { root.appendingPathComponent("shm-" + id) }
    private var bin: URL { root.appendingPathComponent("bin") }
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _outputs: [String] = []
    /// Commands holding this text fail, as boat would say it.
    var refuses: String?
    /// The same, for the next such command only.
    var refusesOnce: String?

    var calls: [Call] { lock.withLock { _calls } }
    var outputs: [String] { lock.withLock { _outputs } }

    init(_ root: URL) {
        self.root = root
        for dir in [home, shm, home(of: "bx2"), shm(of: "bx2"), bin] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        FlockStub.install(in: bin)
        for name in ["sudo", "ufw", "sleep", "mosh-server"] { stub(name, "exit 0") }
        stub("sha256sum", "exec /usr/bin/shasum -a 256 \"$@\"")
        stub("tmux", #"""
        case "$1" in
          has-session) [ -f "$ROOT/tmux$3" ] ;;
          new-session) touch "$ROOT/tmux=$4" ;;
          list-sessions) ls "$ROOT" | sed -n 's/^tmux=//p' ;;
        esac
        """#)
    }

    private func stub(_ name: String, _ body: String) {
        let url = bin.appendingPathComponent(name)
        try? ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The agents end, as in a box that was stopped.
    func endAgents() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("tmux=") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        lock.withLock { _calls.append(Call(command: command, env: env, stdin: stdin)) }
        let isRefused = lock.withLock {
            guard let once = refusesOnce, command.contains(once) else { return false }
            refusesOnce = nil
            return true
        }
        if isRefused { throw BoxError.http(status: 400, code: "bad_request", message: "refused") }
        if let refuses, command.contains(refuses) { throw BoxError.http(status: 400, code: "bad_request", message: "refused") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = env.merging(["HOME": home(of: id).path, "TAKO_SHM_DIR": shm(of: id).path, "ROOT": root.path, "PATH": bin.path + ":/usr/bin:/bin",
                                           "GIT_CONFIG_NOSYSTEM": "1"]) { $1 }
        let result = try ChildProcess.run(process, input: Data((stdin ?? "").utf8), capturesErrors: true, timeout: 120)
        let answer = BoxCommandResult(exitCode: result.exitCode.map(Int.init), stdout: String(decoding: result.output, as: UTF8.self),
                                      stderr: String(decoding: result.errors, as: UTF8.self), timedOut: result.timedOut)
        lock.withLock { _outputs += [answer.stdout, answer.stderr] }
        return answer
    }

    func create(_ request: BoxCreateRequest) async throws -> BoxInfo { throw BoxError.stopped }
    func info(_ id: String) async throws -> BoxInfo { throw BoxError.stopped }
    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws { throw BoxError.stopped }
    func stop(_ id: String) async throws {}
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo { throw BoxError.stopped }
    func extend(_ id: String, ttlSeconds: Int) async throws {}
    func delete(_ id: String) async throws {}
    func list(label: String, value: String) async throws -> [BoxInfo] { [] }
    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess { throw BoxError.stopped }
    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int { throw BoxError.stopped }
    func status(_ id: String, process: Int) async throws -> BoxCommandStatus { .running(stdout: "") }
    func cancel(_ id: String, process: Int) async throws {}
}

/// A project on this Mac with its origin, the user's home, and its box.
@MainActor
final class CarryScene {
    let mac: GitFixture
    let box: LocalBox
    let carry: CloudCarry
    let userHome: String
    let directory: URL
    private(set) var notes: [String] = []
    var root: String { mac.root }
    /// The clone on the box.
    var clone: String { box.home.path + "/work/repo" }

    init() throws {
        mac = try GitFixture()
        mac.write(mac.root, ".gitignore", ".env*\n!.env.example\nnode_modules/\n")
        mac.git(mac.root, "add", "-A")
        mac.git(mac.root, "commit", "-q", "-m", "ignore")
        mac.addOrigin()
        mac.git(mac.root, "remote", "set-head", "origin", "main")
        userHome = mac.folder + "/user"
        directory = URL(fileURLWithPath: mac.folder + "/cloud")
        try FileManager.default.createDirectory(atPath: userHome, withIntermediateDirectories: true)
        box = LocalBox(URL(fileURLWithPath: mac.folder + "/box"))
        carry = CloudCarry(provider: box, directory: directory)
        carry.home = userHome
        carry.ask = { _ in XCTFail("nobody should be asked"); return nil }
    }

    func plan(_ name: String, base: String? = "main", ownWorktree: Bool = true) -> CloudSessionPlan {
        var plan = CloudSessionPlan(sessionID: name, tmuxSession: "tako-" + name, projectRoot: root, projectName: "repo",
                                    repoURL: mac.folder + "/origin.git", remoteDir: "", command: "exec true")
        plan.localRoot = root
        if ownWorktree {
            plan.worktreePath = ".tako/worktrees/" + name
            plan.worktreeBranch = "ht/" + name
            plan.worktreeBase = base
        }
        return plan
    }

    /// What CloudSessions.prepare does around the box's own start.
    @discardableResult
    func start(_ plan: CloudSessionPlan, attended: Bool = true, on id: String = "bx") async throws -> BoxCommandResult {
        notes = []
        return try await startBesides(plan, attended: attended, on: id)
    }

    /// `start` among others, whose notes stay.
    @discardableResult
    func startBesides(_ plan: CloudSessionPlan, attended: Bool = true, on id: String = "bx") async throws -> BoxCommandResult {
        try await setUp(plan, with: await send(plan, attended: attended, on: id))
    }

    private var note: CloudCarry.Note { { [weak self] in self?.notes.append($0) } }

    /// The first half of a start: everything is in the box's RAM.
    func send(_ plan: CloudSessionPlan, attended: Bool = true, on id: String = "bx") async -> CloudCarry.Sent {
        await carry.send(await carry.gather(plan, attended: attended, note: note), plan: plan, to: id, note: note)
    }

    /// The box never set this agent up.
    func fail(_ plan: CloudSessionPlan) { carry.finish(plan, sent: nil, output: nil, note: note) }

    @discardableResult
    func setUp(_ plan: CloudSessionPlan, with sent: CloudCarry.Sent) async throws -> BoxCommandResult {
        let id = sent.box
        let env = BoxBootstrap.environment(for: plan, secrets: [:]).merging(BoxCarry.environment(sent.parcels)) { $1 }
        let result = try await box.run(id, command: BoxBootstrap.script, env: env, stdin: BoxBootstrap.launcher(for: plan), timeoutSeconds: 600)
        XCTAssertTrue(result.succeeded, result.stderr + result.stdout)
        notes += BoxBootstrap.notes(in: result.stdout)
        carry.finish(plan, sent: sent, output: result.stdout, note: note)
        return result
    }

    func onBox(_ path: String, in agent: String? = nil) -> String? {
        try? String(contentsOfFile: place(agent) + "/" + path, encoding: .utf8)
    }

    func place(_ agent: String?) -> String { agent.map { clone + "/.tako/worktrees/" + $0 } ?? clone }
}
