// LIVE_MOVE=1: an agent on this Mac goes to the box, works there and comes back (CloudMove), with
// failures on the way that must leave it where it was. One box. Claude's place is taken on this Mac
// too: that program, its home and its conversations are all in the run's own folder, by way of an
// account that only this run has, so nothing of the user's Claude is read or written.
import AppKit
import Foundation
@testable import Tako

/// The box's stand-in for Claude Code, made to run on this Mac.
@MainActor
enum MacStandIn {
    static let account = AgentAccount(id: "live-check", kind: .claude, name: "Live check")
    /// This program's first argument when it only waits for the stand-in to end. Tako finds what runs in a
    /// pane by its environment, which macOS shows for Claude's program but not for its own `sh` and `sleep`.
    nonisolated static let hold = "hold"
    static var home: URL { ControlPaths.supportDirectory.appendingPathComponent("live/mac") }
    static var notes: URL { home.appendingPathComponent(StandIn.folder) }

    /// Where Tako's launch line looks for `claude`, and what that needs around it.
    static func install() throws {
        let files = FileManager.default
        guard let conversations = account.directory, conversations.path.hasPrefix(ControlPaths.supportDirectory.path + "/") else {
            throw Stop("the run's account isn't in the run's own folder")
        }
        for folder in [conversations.appendingPathComponent("projects"), notes, home.appendingPathComponent(".tako/bin"), AgentIntegration.binDirectory] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: home.appendingPathComponent(".claude"), withDestinationURL: conversations)
        _ = files.createFile(atPath: notes.appendingPathComponent(StandIn.restsFile).path, contents: nil)
        // A line longer than 1024 bytes gets lost in a terminal that edits lines itself, as macOS's does.
        let program = "#!/bin/sh\nHOME=\(shellQuote(home.path)); export HOME\nstty -icanon min 1 time 0 2>/dev/null\n"
            + "if [ \"${1:-}\" != auth ]; then \"$LIVE_PROGRAM\" \(hold) >/dev/null 2>&1 </dev/null & fi\n" + StandIn.program
        AgentIntegration.writeExecutable(program, to: AgentIntegration.binDirectory.appendingPathComponent("claude"))
        // The token goes in by standard input, not as an argument that every process here can read.
        AgentIntegration.writeExecutable(#"""
        #!/bin/sh
        [ "${1:-}" = hook ] || exit 0
        body=$(mktemp) && cat > "$body"
        printf 'header = "X-HT-Session: %s"\nheader = "Authorization: Bearer %s"\n' "$HT_SESSION_ID" "$HT_HOOK_TOKEN" |
          curl -s -m 5 -K - -o /dev/null --data-binary "@$body" "http://127.0.0.1:$LIVE_PORT/hook/claude"
        rm -f "$body"
        """#, to: home.appendingPathComponent(".tako/bin/ht"))
    }

    /// What its pane has beside the user's environment.
    static func environment(_ spec: LaunchSpec) -> [String: String] {
        ["HT_SESSION_ID": spec.id.uuidString, "HT_HOOK_TOKEN": HookServer.token(for: spec.id.uuidString), "LIVE_PORT": String(Bridge.port ?? 0),
         "LIVE_PROGRAM": Bundle.main.executablePath ?? CommandLine.arguments[0]]
    }

    static func report(_ talk: String) -> [String: String] {
        let text = (try? String(contentsOf: notes.appendingPathComponent(talk + ".report"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").reduce(into: [:]) { facts, line in
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { facts[String(parts[0])] = String(parts[1]) }
        }
    }

    /// The process of the last one started for this conversation, while it runs.
    static func running(_ talk: String) -> pid_t? {
        report(talk)["pid"].flatMap { pid_t($0) }.flatMap { kill($0, 0) == 0 ? $0 : nil }
    }

    static func conversations(_ talk: String) -> [URL] {
        let projects = home.appendingPathComponent(".claude/projects").resolvingSymlinksInPath()
        return ((try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent(talk + ".jsonl") }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}

extension Scenario {
    /// A checkout as both sides can tell it: its commit, everything in it, and what is staged.
    private struct Work: Equatable, CustomStringConvertible {
        var head: String, tree: String, status: String
        var description: String { "\(head.prefix(8)) \(tree.prefix(8)) \(status)" }
    }

    /// The .env isn't part of it: only the box is sure to ignore that.
    private func changes(_ status: String) -> String {
        status.split(whereSeparator: { $0 == "\n" || $0 == "|" }).filter { $0 != "?? .env" }.map { $0 + "|" }.joined()
    }

    private func workHere(_ folder: String) throws -> Work {
        let at = URL(fileURLWithPath: folder)
        return Work(head: try git(["rev-parse", "HEAD"], at: at).trimmingCharacters(in: .whitespacesAndNewlines), tree: try treeHere(at),
                    status: changes(try git(["status", "--porcelain", "--untracked-files=all"], at: at)))
    }

    private func workThere(_ agent: Agent, _ box: String) async throws -> Work {
        let there = try await worktreeFacts(agent, box)
        return Work(head: there["head"] ?? "none", tree: there["tree"] ?? "none", status: changes(there["status"] ?? "none"))
    }

    /// The conversation on the box; empty when there is none.
    private func talkThere(_ agent: Agent, _ box: String) async throws -> String {
        try await onBox(box, "cat \"$HOME\"/.claude/projects/*/\(agent.talk).jsonl 2>/dev/null")
    }

    private func runsThere(_ agent: Agent, _ box: String) async throws -> Bool {
        try await onBox(box, "tmux has-session -t \"=\(agent.tmux)\" 2>/dev/null && echo up").contains("up")
    }

    /// The agent's pane now: every move gives it a new one.
    private func again(_ agent: Agent) throws -> Agent {
        guard let pane = (agent.session.surface as? PaneSurface)?.pty, pane.pid > 0 else { throw Stop("\(agent.name) has no pane") }
        return Agent(session: agent.session, pane: pane, clicked: agent.clicked)
    }

    /// One turn: typed, heard, and over.
    private func turn(_ agent: Agent, _ line: String) async throws {
        let mark = agent.pane.mark, typed = Date()
        agent.pane.write(line + "\r")
        let isOver = try await wait(30) {
            let since = hooks[agent.id]?.filter { $0.at >= typed } ?? []
            guard let asked = since.firstIndex(where: { $0.prompt == line }) else { return false }
            return since[asked...].contains { $0.event == "Stop" } && agent.session.state == .idle && agent.pane.shows("\(StandIn.heard) \(line)", since: mark)
        }
        check("\(agent.name) hears “\(line.prefix(24))”, and is idle after its turn", isOver, "\(agent.session.state)\n" + paneLines(agent))
    }

    /// Clicks Move, past the question, and waits for the end. Returns how long it took.
    private func move(_ agent: Agent, patience: Double) async throws -> Double {
        let clicked = Date(), wasCloud = agent.session.spec.isCloud
        store.lastError = nil
        // No yes to a price: the box runs, and a move that needed to start one would have to fail.
        store.startCloudMove(agent.session, project: project, interrupting: false, yes: nil)
        guard let move = store.cloudMoves[agent.session.id] else { throw Stop("the move didn't begin: \(agent.session.state)") }
        move.patience = patience
        var shown: [String] = [], both = false
        let isOver = try await wait(150) {
            // Its card says it is in the cloud only once the one here has ended.
            both = both || (agent.session.spec.isCloud && MacStandIn.running(agent.talk) != nil && !wasCloud)
            if let text = agent.session.cloudMove?.text, shown.last != text { shown.append(text) }
            return store.cloudMoves[agent.session.id] == nil
        }
        guard isOver else {
            // The parts after it would meet this one still running.
            move.cancel()
            let isGone = try await wait(30) { store.cloudMoves[agent.session.id] == nil }
            throw Stop("the move didn't end: \(shown)\(isGone ? "" : ", not even when it was stopped")")
        }
        say("     \(seconds(clicked, Date())): \(shown.joined(separator: " > "))")
        if !wasCloud { check("the one on this Mac never ran on beside one that counts in the cloud", !both) }
        return Date().timeIntervalSince(clicked)
    }

    /// `body` with the box changed for it, and as it was after, also when that fails: the parts after it need that.
    private func with(_ box: String, _ change: String, undo: String, _ body: () async throws -> Void) async throws {
        _ = try await onBox(box, change)
        var problem: Error?
        do { try await body() } catch { problem = error }
        _ = try await onBox(box, undo)
        if let problem { throw problem }
    }

    // MARK: - The scenario

    func thereAndBack() async throws {
        say("-- a new agent on a new box, which signs in there")
        let first = try await start("live-a")
        guard cameUp(first, try await arrival(first, 240)) else { throw Stop("without a box there is nowhere to go") }
        let box = try await boxID(1)
        say("     box 1 is \(box)")
        _ = try await onBox(box, ": > \"$HOME/\(StandIn.folder)/\(StandIn.restsFile)\"")
        let neighbour = try await life(first, box)["agent"]

        say("-- an agent on this Mac, with work of every kind")
        let agent = try await startHere("live-m")
        let ran = MacStandIn.running(agent.talk), before = try workHere(clone.path)
        let files = try Self.files.map { try Data(contentsOf: clone.appendingPathComponent("tako-live/\($0).txt")) }
        try await turn(agent, "live turn 1")
        let left = Left(ran: ran, work: before, talk: MacStandIn.conversations(agent.talk).first.flatMap { try? Data(contentsOf: $0) } ?? Data())
        check("its conversation is in this run's own folder", !left.talk.isEmpty && MacStandIn.conversations(agent.talk).count == 1)

        try await part("to a box where Claude is signed out") {
            let logins = "\"$HOME/\(StandIn.folder)/logins\""
            try await self.with(box, "mv \(logins) \(logins).off", undo: "[ ! -f \(logins).off ] || mv \(logins).off \(logins)") {
                _ = try await self.move(agent, patience: 20)
            }
            try await self.stayed(agent, left, box, why: "isn't signed in")
        }
        try await part("to a box where it doesn't come up") {
            let mute = "\"$HOME/\(StandIn.folder)/\(agent.talk).mute\""
            try await self.with(box, ": > \(mute)", undo: "rm -f \(mute)") { _ = try await self.move(agent, patience: 15) }
            try await self.stayed(agent, left, box, why: "didn't report in")
        }

        say("-- to the box")
        _ = try await move(agent, patience: 90)
        let there = try await arrivedThere(agent, left, box)
        try await noParcel(box)
        say("-- it works there")
        try await turn(there, "live do work")
        let aside = try await workAside(there, box)
        let done = try await workThere(there, box)
        check("its work there is of every kind too", done.head != before.head && done.tree != before.tree
              && ["M  tako-live/staged.txt|", " M tako-live/unstaged.txt|", "?? tako-live/later.txt|"].allSatisfy(done.status.contains), done.description)

        try await part("back to this Mac, with a repository of its own in the folder") { try await self.refusedForNested(there, box) }
        try await part("back to this Mac, with a no to a file Claude would load by itself") { try await self.refusedHere(there, box) }

        say("-- back to this Mac")
        let talk = try await talkThere(there, box)
        _ = try await move(there, patience: 60)
        try await arrivedHere(there, done, talk: talk, before: before, files: files, box)
        try await part("what it had beside its folder") { try self.asideArrived(agent, aside) }
        try await noParcel(box)
        let same = try await life(first, box)["agent"]
        check("the other agent on the box ran on", same != nil && same == neighbour, "\(same ?? "none"), not \(neighbour ?? "none")")
        check("only one question: whether that file may run here", questions.count == 1, "\(questions)")

        let last = MacStandIn.running(agent.talk)
        agent.session.surface.destroy()
        let isGone = try await wait(10) { last.map { kill($0, 0) != 0 } ?? true }
        check("nothing is left running on this Mac", isGone)
    }

    /// Git keeps these outside the agent's branch and folder, or doesn't show them.
    private struct Aside {
        var branch: String, stash: String
    }

    private func workAside(_ agent: Agent, _ box: String) async throws -> Aside {
        let made = try await facts(box, """
        cd "\(folder(agent))" || exit 1
        g() { git -c user.name=live -c user.email=live@example.invalid "$@"; }
        echo gen.txt > tako-live/.gitignore
        echo staged > tako-live/gen.txt && git add -f tako-live/gen.txt && echo "edited again" > tako-live/gen.txt
        g stash store -m "live stash" "$(g stash create)" && echo "stash=$(git rev-parse refs/stash)"
        git branch live-second "$(g commit-tree -p HEAD -m second "HEAD^{tree}")" && echo "branch=$(git rev-parse live-second)"
        """)
        guard let branch = made["branch"], let stash = made["stash"], !branch.isEmpty, !stash.isEmpty else { throw Stop("the box made no stash or branch: \(made)") }
        return Aside(branch: branch, stash: stash)
    }

    private func asideArrived(_ agent: Agent, _ aside: Aside) throws {
        let folder = URL(fileURLWithPath: agent.session.spec.workPath)
        func line(_ arguments: [String]) throws -> String { try git(arguments, at: folder).trimmingCharacters(in: .whitespacesAndNewlines) }
        let branches = try line(["for-each-ref", "--format=%(objectname) %(refname:lstrip=2)", "refs/heads"]).split(separator: "\n").map(String.init)
        check("its second branch came along", branches.contains(aside.branch + " live-second"), "\(branches)")
        check("its stash came along, as a branch", branches.contains { $0.hasPrefix(aside.stash) && $0.hasSuffix("-stash-1") }, "\(branches)")
        let stashes = try line(["stash", "list"]), refs = try line(["for-each-ref", "refs/tako/move"])
        check("the user's own stashes are as they were, and nothing else of the move is in git", stashes.isEmpty && refs.isEmpty, stashes + refs)
        let staged = try line(["show", ":tako-live/gen.txt"]), now = try String(contentsOf: folder.appendingPathComponent("tako-live/gen.txt"), encoding: .utf8)
        check("a file git ignores, staged and edited again, is as it was on the box", staged == "staged" && now == "edited again\n", "\(staged), \(now)")
    }

    private func noParcel(_ box: String) async throws {
        let left = try await onBox(box, "ls -A \"$HOME/.tako/moves\" 2>/dev/null").split(separator: "\n")
        check("nothing that was packed is left on the box", left.isEmpty, "\(left)")
    }

    private func refusedForNested(_ agent: Agent, _ box: String) async throws {
        let ran = try await life(agent, box)["agent"], nested = "\"\(folder(agent))/tako-live/nested\""
        try await with(box, "git init -q \(nested) && git -C \(nested) -c user.name=live -c user.email=live@example.invalid commit -q --allow-empty -m inside", undo: "rm -rf \(nested)") {
            _ = try await move(agent, patience: 20)
        }
        let said = store.lastError?.detail ?? "nothing", now = try await life(agent, box)["agent"]
        check("the user is told which folder keeps it there", said.contains("tako-live/nested/ is a repository of its own"), said)
        check("it goes on in the cloud, as the same process", agent.session.spec.isCloud && ran != nil && now == ran, "\(now ?? "none"), not \(ran ?? "none")")
        try await noParcel(box)
    }

    /// The agent on this Mac before it moved.
    private struct Left {
        var ran: pid_t?
        var work: Work
        var talk: Data
    }

    private func startHere(_ name: String) async throws -> Agent {
        try MacStandIn.install()
        var spec = LaunchSpec(label: name, kind: .claude, cwd: clone.path)
        spec.cloud = false
        spec.account = MacStandIn.account.id
        Wire.shared.watch(token: HookServer.remoteToken(for: spec.id.uuidString))
        let clicked = Date(), session = await store.launch(spec, select: true)
        guard let pane = (session.surface as? PaneSurface)?.pty, pane.pid > 0 else { throw Stop("\(name) has no pane") }
        _ = try await wait(5) { !pane.text().isEmpty }
        session.surfacePwdChanged(clone.path)
        let agent = Agent(session: session, pane: pane, clicked: clicked)
        agents.append(agent)
        let isUp = try await wait(20) { session.state == .idle && pane.shows("\(StandIn.ready) new \(agent.talk)") && MacStandIn.running(agent.talk) != nil }
        check("\(name) runs on this Mac", isUp, "\(session.state)\n" + paneLines(agent))
        guard isUp else { throw Stop("without it there is nothing to move") }
        return agent
    }

    /// After a move that failed: the same process, nothing of it changed, and nothing on the box.
    private func stayed(_ agent: Agent, _ left: Left, _ box: String, why: String) async throws {
        let said = store.lastError.map { "\($0.headline) \($0.detail)" } ?? "nothing"
        check("the user is told why", said.contains(why), said)
        check("it is still on this Mac, as the same process", !agent.session.spec.isCloud && left.ran != nil && MacStandIn.running(agent.talk) == left.ran,
              "\(MacStandIn.running(agent.talk).map(String.init) ?? "none"), not \(left.ran.map(String.init) ?? "none")")
        let work = try workHere(clone.path)
        check("its files are untouched", work == left.work, "\(work), not \(left.work)")
        check("its conversation is untouched", MacStandIn.conversations(agent.talk).map { try? Data(contentsOf: $0) } == [left.talk])
        let runs = try await runsThere(agent, box), talk = try await talkThere(agent, box)
        let folders = try await onBox(box, "ls \"$HOME/work/\(project.name)/.claude/worktrees\"").split(separator: "\n").map(String.init)
        check("nothing of it is left on the box: no process, no conversation, no folder", !runs && talk.isEmpty && folders == [agents[0].worktree],
              "process \(runs), conversation \(talk.count) bytes, folders \(folders)")
        check("Tako takes no hooks from a copy of it", !CloudRegistry.contains(agent.id))
    }

    private func arrivedThere(_ old: Agent, _ left: Left, _ box: String) async throws -> Agent {
        let session = old.session
        guard session.spec.isCloud else { throw Stop("it is still on this Mac: \(store.lastError?.detail ?? "no reason given")") }
        let isEnded = try await wait(10) { left.ran.map { kill($0, 0) != 0 } ?? false }
        check("the one on this Mac has ended", isEnded)
        let agent = try again(old)
        let isUp = try await wait(60) { CloudSessions.attached(session.id) && agent.pane.shows("\(StandIn.ready) resume \(agent.talk)") }
        let runs = try await runsThere(agent, box)
        check("it runs on the box, and its pane shows it", isUp && runs, "\n" + paneLines(agent))
        check("on the box it was given", session.spec.cloudBox == project.key, session.spec.cloudBox ?? "none")
        let work = try await workThere(agent, box), here = try workHere(clone.path)
        check("same commit, same files, same staged there", work == left.work, "\(work), not \(left.work)")
        check("its folder on this Mac is as it was", here == left.work, "\(here), not \(left.work)")
        let env = try await worktreeFacts(agent, box)["env"]
        check(".env is there as well", env == envSum)
        let talk = try await talkThere(agent, box)
        check("the whole conversation is there, and goes on in the same file", talk.hasPrefix(String(decoding: left.talk, as: UTF8.self)) && talk.utf8.count > left.talk.count,
              "\(talk.utf8.count) bytes, \(left.talk.count) left")
        try await isTold(agent, "Tako moved you from the user s Mac") { try await self.talkThere(agent, box) }
        try await turn(agent, "live turn 2")
        return agent
    }

    /// It is told once, and is idle after that.
    private func isTold(_ agent: Agent, _ words: String, _ talk: @escaping () async throws -> String) async throws {
        func bare(_ text: String) -> String { text.filter(\.isLetter) }
        let isDone = try await wait(40) { agent.session.pendingMessages.isEmpty && agent.session.state == .idle && hooks[agent.id]?.contains { bare($0.prompt ?? "").hasPrefix(bare(words)) } == true }
        let told = try await talk().split(separator: "\n").filter { bare(String($0)).contains(bare(words)) }.count
        check("it is told of the move, once", isDone && told == 1, "\(told) times, \(agent.session.pendingMessages.count) messages wait, \(agent.session.state)\n" + paneLines(agent))
    }

    private func refusedHere(_ agent: Agent, _ box: String) async throws {
        let ran = try await life(agent, box)["agent"], here = try git(["worktree", "list", "--porcelain"]), branches = try git(["branch", "--list"])
        let kept = "\"$HOME/\(StandIn.folder)/mcp.kept\""
        try await with(box, "cd \"\(folder(agent))\" && { [ ! -f .mcp.json ] || cp .mcp.json \(kept); } && echo '{\"mcpServers\":{\"live\":{\"command\":\"true\"}}}' > .mcp.json",
                       undo: "cd \"\(folder(agent))\" && rm -f .mcp.json && { [ ! -f \(kept) ] || mv \(kept) .mcp.json; }") {
            _ = try await move(agent, patience: 20)
        }
        check("Tako asks before the file is on this Mac for Claude to load", questions.last == CloudMoveQuestion.trustTitle(agent.name), "\(questions)")
        let now = try await life(agent, box)["agent"]
        check("after a no it goes on in the cloud, as the same process", agent.session.spec.isCloud && ran != nil && now == ran, "\(now ?? "none"), not \(ran ?? "none")")
        let after = try git(["worktree", "list", "--porcelain"]), left = try git(["branch", "--list"])
        check("no folder and no branch of it stays on this Mac", after == here && left == branches, after)
        check("and nothing of it runs here", MacStandIn.running(agent.talk) == nil)
    }

    private func arrivedHere(_ old: Agent, _ done: Work, talk: String, before: Work, files left: [Data], _ box: String) async throws {
        let session = old.session
        guard !session.spec.isCloud else { throw Stop("it is still in the cloud: \(store.lastError?.detail ?? "no reason given")") }
        let agent = try again(old), folder = session.spec.workPath
        let isUp = try await wait(30) { agent.pane.shows("\(StandIn.ready) resume \(agent.talk)") && MacStandIn.running(agent.talk) != nil }
        check("it runs on this Mac again, and its pane shows it", isUp, "\n" + paneLines(agent))
        let isEnded = try await wait(15) { (try? await runsThere(agent, box)) == false }
        check("the one on the box has ended", isEnded)
        let cwd = MacStandIn.report(agent.talk)["cwd"].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        check("in a new folder of its own", session.spec.isWorktree && cwd == URL(fileURLWithPath: folder).resolvingSymlinksInPath().path, "\(cwd ?? "none"), not \(folder)")
        let work = try workHere(folder), main = try workHere(clone.path)
        check("same commit, same files, same staged as on the box", work == done, "\(work), not \(done)")
        // The new folder is in the clone, where git may show it.
        let others = main.status.split(separator: "|").filter { !$0.contains(".claude/worktrees/") }.map { $0 + "|" }.joined()
        let same = try Self.files.map { try Data(contentsOf: clone.appendingPathComponent("tako-live/\($0).txt")) } == left
        check("the folder it left from is as it was", main.head == before.head && others == before.status && same, "\(main), not \(before)")
        let files = MacStandIn.conversations(agent.talk), now = files.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        check("the whole conversation is here, and goes on in one file", files.count == 1 && now.hasPrefix(talk) && now.utf8.count > talk.utf8.count,
              "\(files.count) files, \(now.utf8.count) bytes, \(talk.utf8.count) on the box")
        check("Tako takes no more hooks from the box for it", !CloudRegistry.contains(agent.id))
        try await isTold(agent, "Tako moved you from the cloud box back") { files.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "" }
        try await turn(agent, "live turn 3")
        // Two at work would each have written turns of their own.
        let turns = (files.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").split(separator: "\n").compactMap { line -> String? in
            let entry = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], text = entry?["text"] as? String
            return text?.hasPrefix("live ") == true ? text : nil
        }
        check("every turn is in it once, in order", turns == ["live turn 1", "live turn 2", "live do work", "live turn 3"], "\(turns)")
    }

    /// What Tako's own window does on its rounds (AppDelegate), which no window does here.
    func lookAround() {
        for session in store.sessions where session.kind == .claude {
            let isCloud = session.spec.isCloud
            guard isCloud ? sessions.remoteAlive(session.id) : session.spec.agentSessionId.flatMap(MacStandIn.running) != nil else { continue }
            session.agentProcessSeen = true
            if isCloud, session.state == .starting, session.showsAgentPrompt { session.apply(.processStarted, source: "process", force: session.stateOnceUp) }
            session.retryPendingMessages()
        }
    }
}
