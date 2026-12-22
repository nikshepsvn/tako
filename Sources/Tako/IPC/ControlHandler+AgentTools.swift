import Foundation

/// A value, or the reply that refuses it.
enum Checked<Value> {
    case success(Value)
    case failure(ControlResponse)
}

/// The worker agents' coordination tools: wait_for, agent_changes, team_board, server_logs and
/// notify_user. Waiting, reading changes and reading logs are reads, so they follow read's rules
/// (anyone, but only the user reads shells). Posting, claiming and notifying act as the caller,
/// so they need an agent terminal to act as.
extension ControlHandler {
    static let defaultClaimMinutes = 120
    static let maxClaimPaths = 20
    static let maxNote = 1000

    /// list_terminals rows, with the files each agent claimed.
    func listedInfo(_ session: TerminalSession) -> SessionInfo {
        var info = session.info()
        info.claims = store.claims(of: session)
        return info
    }

    /// A terminal an agent may read: anything but a shell, which only the user reads.
    private func readable(_ name: String?) -> Checked<TerminalSession> {
        guard let target = resolve(name) else { return .failure(notFound(name)) }
        if !isUser, target.kind == .shell, target.id != callerSession?.id {
            return .failure(.failure("@\(target.label) is a shell; agents can't read shells"))
        }
        if target.kind == .browser { return .failure(.failure("@\(target.label) is a browser; use the browser tools")) }
        return .success(target)
    }

    // MARK: - read_terminal

    /// More than this is rarely read and always paid for.
    static let readLimit = 12_000

    /// Another terminal for an agent: its state first, then what it shows, without the lines that
    /// would only repeat.
    func readForAgent(_ target: TerminalSession, _ request: ControlRequest) -> ControlResponse {
        let state = store.describeForWait(target)
        if request.flag == true {
            switch lastAnswer(of: target) {
            case .success(let answer): return .success(text: state + "\n\n" + Self.tail(answer, more: "read_terminal without last_reply shows its screen"))
            case .failure(let refusal): return refusal
            }
        }
        // A question it's blocked on has to be read whole.
        let asked = max(1, min(request.lines ?? 40, 2000)), lines = target.state.needsAttention ? max(asked, 80) : asked
        let raw = target.asleepScreen.map { $0.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n") }
            ?? target.surface.readText(lastLines: lines)
        let screen = LogTail.lines(raw).map(Self.shortRule).joined(separator: "\n")
        let earlier = AgentTranscript.beyondScreen(conversation(of: target, screen: raw, lines: lines), screen: screen)
        let text = AgentTranscript.compose(conversation: earlier, screen: screen, lines: lines)
        guard !text.isEmpty else { return .success(text: state + "\n(nothing on screen)") }
        return .success(text: state + "\n" + Self.tail(text, more: "last_reply gives only an agent's answer, server_logs filters a server's output"))
    }

    private func lastAnswer(of target: TerminalSession) -> Checked<String> {
        guard target.kind.isAgent else {
            return .failure(.failure("@\(target.label) is a \(target.kind.displayName.lowercased()); only agents have a last reply. Leave out last_reply"))
        }
        if let answer = target.lastReply, !answer.isEmpty { return .success(answer) }
        let working = target.state.key == AgentState.working.key
        return .failure(.failure("@\(target.label) has no finished answer" + (working ? " yet: it is still working. wait_for it" : " that Tako saw")
            + ", or read it without last_reply"))
    }

    /// The end of `text` when it is over the limit, from a line's start.
    static func tail(_ text: String, limit: Int = readLimit, more: String) -> String {
        guard text.count > limit else { return text }
        let end = text.suffix(limit)
        let whole = end.firstIndex(of: "\n").map { end[end.index(after: $0)...] } ?? end
        return "(only the last \(limit) characters; \(more))\n" + whole
    }

    /// A line drawn across the screen says as much in four characters.
    static func shortRule(_ line: String) -> String {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard text.count > 8, let first = text.first, "─━═-=_".contains(first), text.allSatisfy({ $0 == first }) else { return line }
        return String(repeating: first, count: 4)
    }

    // MARK: - wait_for

    static let maxWaitTargets = 16

    /// One terminal, or several (`terminals`) with `mode` all or any; each follows read's rules.
    func waitFor(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        let names = ([request.target] + (request.targets ?? []).map { Optional($0) })
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard names.count <= Self.maxWaitTargets else { return reply(.failure("wait on at most \(Self.maxWaitTargets) terminals at once")) }
        var targets: [TerminalSession] = []
        for name in names.isEmpty ? [nil] : names.map(Optional.some) {
            switch readable(name) {
            case .success(let session):
                if session.id == callerSession?.id { return reply(.failure("that's you; wait on another terminal")) }
                if !targets.contains(where: { $0 === session }) { targets.append(session) }
            case .failure(let response):
                return reply(response)
            }
        }
        let timeout = TimeInterval(max(1, min(request.timeout ?? agentWaitDefault, agentWaitMax)))
        let goal: (AgentWait.Goal, NSRegularExpression?)
        switch waitGoal(request, targets) {
        case .success(let parsed): goal = parsed
        case .failure(let response): return reply(response)
        }
        guard let mode = WaitGroup.Mode(rawValue: request.mode ?? "all") else { return reply(.failure("mode must be all or any")) }
        let call = request.call, before = Set(store.agentTools.waits.keys)
        let answer: ControlServer.Reply = { response in
            DispatchQueue.main.async { MainActor.assumeIsolated { HeldCalls.finished(call) } }
            reply(response)
        }
        if targets.count == 1 {
            store.startWait(on: targets[0], caller: callerSession?.id, goal: goal.0, regex: goal.1, timeout: timeout, reply: answer)
        } else {
            store.startGroupWait(on: targets, caller: callerSession?.id, goal: goal.0, regex: goal.1, mode: mode, timeout: timeout, reply: answer)
        }
        let opened = Set(store.agentTools.waits.keys).subtracting(before)
        guard !opened.isEmpty else { return }
        // A cancelled wait must not go on counting toward the caller's limit.
        HeldCalls.ifCallerLeaves(call) { [store] in
            store.dropWaits(opened)
            reply(.failure("cancelled"))
        }
    }

    /// What the wait is for: a pattern in the output, or `until` (done by default).
    private func waitGoal(_ request: ControlRequest, _ targets: [TerminalSession]) -> Checked<(AgentWait.Goal, NSRegularExpression?)> {
        if let pattern = request.pattern, !pattern.isEmpty {
            guard let regex = LogTail.regex(pattern) else { return .failure(.failure("pattern is empty")) }
            return .success((.output, regex))
        }
        guard let goal = AgentWait.Goal(rawValue: request.text ?? "done"), goal != .output else {
            return .failure(.failure("until must be done, needs-input or exited (or pass a pattern)"))
        }
        if goal == .needsInput, let other = targets.first(where: { !$0.kind.isAgent }) {
            return .failure(.failure("@\(other.label) is a \(other.kind.displayName.lowercased()); only agents wait for input"))
        }
        return .success((goal, nil))
    }

    // MARK: - agent_changes

    /// Git runs off the main thread; the report comes back as one block of text.
    func changes(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        let target: TerminalSession
        if request.target?.isEmpty ?? true {
            guard let me = callerAgent else { reply(.failure("say whose changes")); return }
            target = me
        } else {
            switch readable(request.target) {
            case .success(let session): target = session
            case .failure(let response): reply(response); return
            }
        }
        guard target.kind.isAgent else {
            reply(.failure("@\(target.label) is a \(target.kind.displayName.lowercased()), not an agent with a workspace"))
            return
        }
        guard !target.spec.isCloud else {
            return reply(.failure("@\(target.label) runs in a cloud box, so its files aren't on this Mac. Ask it with send_message, or read what it reported with read_terminal"))
        }
        guard ["branch", "uncommitted"].contains(request.text ?? "branch") else { return reply(.failure("scope must be branch or uncommitted")) }
        let root = store.workspaceRoot(of: target)
        let paths = (request.paths ?? []).compactMap { ClaimPath.normalize($0, root: root) }
        let (path, base, label) = (target.spec.workPath, target.spec.baseBranch, target.label)
        let uncommitted = request.text == "uncommitted", patch = request.flag == true
        let shared = sharedFolderNote(target)
        DispatchQueue.global(qos: .userInitiated).async {
            let report = AgentChanges.report(at: path, base: base, uncommitted: uncommitted, patch: patch, paths: paths)
            reply(.success(text: "@\(label): " + shared + report))
        }
    }

    /// Git knows folders, not authors: in one several agents work in, these aren't all `target`'s.
    private func sharedFolderNote(_ target: TerminalSession) -> String {
        let others = store.sessions.filter {
            $0 !== target && $0.kind.isAgent && !$0.isSumi && !$0.spec.isCloud && $0.spec.workPath == target.spec.workPath
        }
        if !others.isEmpty {
            return "shares its folder with \(others.map { "@" + $0.label }.joined(separator: ", ")), so some of these changes may be theirs.\n"
        }
        return target.spec.isWorktree ? "" : "works in the main checkout, not a worktree of its own, so some of these changes may be the user's.\n"
    }

    // MARK: - team_board

    func board(_ request: ControlRequest) -> ControlResponse {
        let action = request.text ?? "read"
        if action == "read", isUser, let target = resolve(request.target) {
            return .success(text: store.readBoard(for: target, since: request.since.flatMap { Int($0) }, limit: .max))
        }
        guard let agent = callerAgent else { return .failure("the team board works from inside an agent terminal") }
        switch action {
        case "read":
            return .success(text: store.readBoard(for: agent, since: request.since.flatMap { Int($0) }))
        case "note":
            let text = sanitizeMessage(request.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .failure("a note needs text") }
            guard text.count <= Self.maxNote else {
                return .failure("that note is \(text.count) characters; the most is \(Self.maxNote). Nothing was posted: put the details in a file and post its path")
            }
            return .success(text: store.postNote(text, by: agent))
        case "claim":
            switch claimPaths(request.paths, for: agent) {
            case .success(let paths):
                let minutes = max(5, min(request.timeout ?? Self.defaultClaimMinutes, 1440))
                return .success(text: store.claimFiles(paths, by: agent, minutes: minutes))
            case .failure(let response):
                return response
            }
        case "release":
            guard let raw = request.paths, !raw.isEmpty else { return .success(text: store.releaseFiles(nil, by: agent)) }
            switch claimPaths(raw, for: agent) {
            case .success(let paths): return .success(text: store.releaseFiles(paths, by: agent))
            case .failure(let response): return response
            }
        default:
            return .failure("action must be read, note, claim or release")
        }
    }

    /// Claimed paths, relative to the project. Every path must make sense, or nothing is claimed.
    private func claimPaths(_ raw: [String]?, for agent: TerminalSession) -> Checked<[String]> {
        let raw = raw ?? []
        guard !raw.isEmpty else { return .failure(.failure("pass the paths to claim")) }
        guard raw.count <= Self.maxClaimPaths else { return .failure(.failure("claim at most \(Self.maxClaimPaths) paths at once; use a folder or a glob")) }
        let root = store.workspaceRoot(of: agent)
        var paths: [String] = []
        for path in raw {
            guard let normalized = ClaimPath.normalize(sanitizeMessage(path), root: root) else {
                return .failure(.failure("\(path) isn't a path inside your workspace"))
            }
            if !paths.contains(normalized) { paths.append(normalized) }
        }
        return .success(paths)
    }

    // MARK: - server_logs

    /// Lines Tako keeps and searches; a cursor stands for all of them.
    static let logWindow = 2000
    static let grepBudget: TimeInterval = 1

    /// The agent's own pattern is searched for off the main thread, for a limited time, so no
    /// pattern can hold up the app.
    func logs(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        let target: TerminalSession
        switch readable(request.target) {
        case .success(let session): target = session
        case .failure(let response): return reply(response)
        }
        let all = LogTail.lines(store.recentOutput(of: target, lines: Self.logWindow))
        var found = LogLines(limit: max(1, min(request.lines ?? 100, 500)), lines: all)
        if let since = request.since, !since.isEmpty {
            found.isFiltered = true
            if let newer = store.agentTools.logMarks.newer(than: since, in: all, of: target.id) {
                found.lines = newer
            } else {
                found.notes.append("(cursor not found: the output was cleared or moved past it, or Tako restarted; showing everything kept)")
            }
        }
        if request.flag == true {
            found.isFiltered = true
            found.lines = LogTail.errors(found.lines)
        }
        let state = "@\(target.label) is \(target.state.key)" + (target.state.detail.map { " (\($0))" } ?? "")
        found.footer = "── \(state) · cursor \(store.agentTools.logMarks.add(all, of: target.id)) (pass as since for newer lines) ──"
        guard let grep = request.pattern, let regex = LogTail.regex(grep) else { return reply(.success(text: found.text)) }
        found.isFiltered = true
        if LogTail.isPlainText(grep) { found.notes.append("(grep isn't a valid regular expression, so it was searched for as plain text)") }
        DispatchQueue.global(qos: .userInitiated).async { [found] in
            var found = found
            do { found.lines = try LogTail.matching(regex, in: found.lines, budget: Self.grepBudget) } catch {
                return reply(.failure(PatternTooSlow.advice))
            }
            reply(.success(text: found.text))
        }
    }

    // MARK: - notify_user

    func notifyUser(_ request: ControlRequest) -> ControlResponse {
        guard let agent = callerAgent else { return .failure("notify_user works from inside an agent terminal") }
        let text = sanitizeMessage(request.text ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return .failure("say what the user should know") }
        let kept = String(text.prefix(200))
        switch store.notifyUser(kept, from: agent) {
        case .success(let reply): return .success(text: reply + (kept == text ? "" : ". It was cut to 200 characters: \(kept)"))
        case .failure(let error): return .failure(error.description)
        }
    }

    // MARK: - task_result

    func taskResult(_ request: ControlRequest) -> ControlResponse {
        guard let agent = callerAgent, !agent.isSumi else { return .failure("task_result works from inside an agent that was given a task") }
        switch TaskReport.read(status: request.text, summary: request.label, tests: request.note) {
        case .success(let report): return .success(text: store.recordTaskReport(report, by: agent))
        case .failure(let error): return .failure(error.description)
        }
    }
}

/// A server_logs reply while it is put together.
struct LogLines {
    var limit: Int
    var lines: [String]
    var notes: [String] = []
    var isFiltered = false
    var footer = ""

    var text: String {
        let shown = lines.suffix(limit), left = lines.count - shown.count
        // An unfiltered tail always has more above it; that needs no saying.
        let cut = isFiltered && left > 0 ? ["(\(left) earlier matching lines left out)"] : []
        let body = shown.isEmpty ? (isFiltered ? "(no matching lines)" : "(no output)") : shown.joined(separator: "\n")
        return (notes + cut + [body, footer]).joined(separator: "\n")
    }
}
