import Foundation

/// Everything a cloud agent's pane needs, decided once at launch and saved as
/// `cloud/sessions/<id>.json`, so every reattach prepares the same session.
struct CloudSessionPlan: Codable, Equatable {
    var sessionID: String
    /// The tmux session on the box: one per Tako session, kept across reattaches.
    var tmuxSession: String
    var projectRoot: String
    var projectName: String
    var repoURL: String
    /// The agent's folder relative to ~/work/<repo>; empty for the repo root.
    var remoteDir: String
    /// The agent's own worktree: created on the box at this path relative to the clone.
    var worktreePath: String?
    var worktreeBranch: String?
    var worktreeBase: String?
    /// The agent command line run inside tmux (see `RemoteAgentCommand`).
    var command: String
    /// The same with the task as its first prompt, for the session's first start only; cleared
    /// once the session exists, so a later recreate resumes instead of repeating the task.
    var firstCommand: String?
    /// HT_LABEL and HT_CHANNELS for the agent's environment on the box.
    var label: String?
    var channels: Bool?
    /// The agent hasn't run on the box yet; false once it has. A plan from before this was kept
    /// has none, and counts as new at worst: one more look at this Mac's git state.
    var firstStart: Bool?
    /// Which of the project's boxes it is on; nil for the first.
    var box: Int?
    /// The checkout on this Mac the agent was started in, whose work goes along (LocalWork).
    var localRoot: String?
    /// The user started it, here: they can be asked, and their uncommitted work goes along.
    var byUser: Bool?
    /// Whose sign-in it runs on (BoxSignIn); nil for the CLI's default account.
    var kind: SessionKind?
    var account: String?
    /// Set when the agent on the box must be ended and started again, on another account or
    /// sign-in; cleared once it has been.
    var replace: String?
    var sessionEnv: Bool?

    var project: CloudProject { CloudProject(root: projectRoot, name: projectName, box: box ?? 1) }

    /// The plan for setting the session up again. Codex and agy name their conversation only once
    /// they run, so a command written before the first start would begin a new one; `spec` is the
    /// session as it is now. Whose sign-in it runs on is always the session's: it may have been
    /// moved, or its plan be from before plans said so.
    func again(for spec: LaunchSpec?) -> CloudSessionPlan {
        guard let spec else { return self }
        var plan = self
        plan.kind = spec.kind
        plan.account = spec.account
        if firstStart == false { plan.command = RemoteAgentCommand.line(for: spec, resume: true, task: nil) }
        return plan
    }
}

/// Builds the pane's side of a cloud session: the ssh config and the mosh/ssh lines that
/// attach to the agent's tmux session, and the local attach loop that runs them.
enum CloudTransport {
    static var keyPath: String { expandTilde("~/.ssh/ascii_box_ed25519") }
    static let moshPorts = BoxBootstrap.moshPorts

    // MARK: - ssh config

    /// One Host block per route under the box's alias, so the commands carry no addresses and
    /// the host key stays pinned (`HostKeyAlias`) while the address changes on every resume.
    static func sshConfig(for endpoint: BoxEndpoint, keyPath: String = CloudTransport.keyPath) -> String {
        var blocks: [String] = []
        let common = [
            "  User \(endpoint.user)",
            "  IdentityFile \"\(keyPath)\"",
            "  IdentitiesOnly yes",
            "  HostKeyAlias \(endpoint.hostKeyAlias)",
            "  UserKnownHostsFile \"\(endpoint.knownHostsPath)\"",
            "  StrictHostKeyChecking yes",
            "  ServerAliveInterval 15",
            "  ServerAliveCountMax 4",
            "  ConnectTimeout 10",
        ]
        if let ipv6 = endpoint.ipv6 {
            blocks.append((["Host \(endpoint.hostKeyAlias)", "  HostName \(ipv6)"] + common).joined(separator: "\n"))
        }
        if let host4 = endpoint.host4 {
            blocks.append((["Host \(endpoint.hostKeyAlias)-4", "  HostName \(host4)", "  Port \(endpoint.port4 ?? 22)"] + common)
                .joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Pane commands

    /// mosh to the box's IPv6 address (UDP straight to the machine, local echo, survives sleep
    /// and Wi-Fi changes). TERM is xterm-256color because mosh-client hangs probing colours under
    /// xterm-ghostty, and the box has no Ghostty terminfo yet.
    /// `-u`: tmux goes by the box's language, and without one draws "❯" and accents as "_".
    static func moshCommand(endpoint: BoxEndpoint, session: String, configPath: String) -> String? {
        guard endpoint.ipv6 != nil else { return nil }
        let ssh = "ssh -F \(shellQuote(configPath))"
        return "TERM=xterm-256color mosh --predict=always -p \(moshPorts) --ssh=\(shellQuote(ssh)) "
            + "\(endpoint.hostKeyAlias) -- tmux -u attach -t =\(session)"
    }

    /// ssh through boat's IPv4 NAT port, for Macs with no IPv6 route or where UDP is blocked.
    static func sshCommand(endpoint: BoxEndpoint, session: String, configPath: String) -> String? {
        guard endpoint.host4 != nil else { return nil }
        return "TERM=xterm-256color ssh -F \(shellQuote(configPath)) -tt \(endpoint.hostKeyAlias)-4 "
            + shellQuote("tmux -u attach -t =\(session)")
    }

    /// The answer to one attach request, sourced by the attach loop.
    static func readyFile(endpoint: BoxEndpoint, session: String, configPath: String, forceSSH: Bool) -> String {
        let mosh = forceSSH ? nil : moshCommand(endpoint: endpoint, session: session, configPath: configPath)
        let ssh = sshCommand(endpoint: endpoint, session: session, configPath: configPath)
        return "TAKO_BOX=\(shellQuote(endpoint.boxID))\nTAKO_MOSH=\(shellQuote(mosh ?? ""))\nTAKO_SSH=\(shellQuote(ssh ?? ""))\n"
    }

    /// The line typed into the pane's shell. `exec`, so no shell is left behind the attach loop:
    /// whatever later reaches this pane, text can't run as a command on the Mac. `mayStart`: the
    /// user asked for this agent, so a stopped box may be started for it.
    static func launchLine(scriptPath: String, sessionID: String, mayStart: Bool) -> String {
        "exec \(shellQuote(scriptPath)) \(sessionID) \(mayStart ? "start" : "attach")\n"
    }

    /// The line for a cloud agent that can't be launched: says why and starts nothing. Also
    /// `exec`, so the pane holds no shell that could be taken for the agent.
    static func failureLine(_ message: String) -> String {
        let script = "printf '\\033[2m[tako] %s\\033[0m\\n' \(shellQuote("Cloud: " + message)) "
            + "'Nothing was started. Restart this terminal once that is fixed, or press Return to close it.'; read -r _; exit 0"
        return "exec /bin/sh -c \(shellQuote(script))\n"
    }

    /// The local attach loop (POSIX sh). It asks Tako for the box by dropping a request file,
    /// waits for Tako's answer (`<id>.ready.<nonce>` or `<id>.error.<nonce>`), attaches, and on
    /// an unexpected exit says so on one line and asks again with backoff: tmux keeps the agent
    /// alive meanwhile. After a clean exit (the agent ended, or tmux was detached) it waits for
    /// Return. Only the first request of a launch and Return ask for a stopped box to be started;
    /// every other attempt says "attach". When the box is gone for good Tako answers
    /// `<id>.lost.<nonce>`: Return then asks for a new, empty one ("replace"), and nothing else
    /// does. Meanwhile Tako may drop lines to show as `<id>.note.<nonce>.<n>`, and keeps what it is
    /// doing right now in `<id>.step.<nonce>`, shown with the seconds on a line of its own.
    /// `<id>.attached` exists only while mosh or ssh runs: Tako types into the pane only then.
    static let attachScript = #"""
    #!/bin/sh
    # Tako cloud pane, written by Tako on every launch: do not edit.
    id="$1"
    dir=$(cd "$(dirname "$0")" && pwd)
    st="$dir/sessions"
    req="$dir/requests"
    mkdir -p "$st" "$req"
    echo $$ > "$st/$id.pid"
    rm -f "$st/$id.attached"
    trap 'if [ "$(cat "$st/$id.pid" 2>/dev/null)" = "$$" ]; then rm -f "$st/$id.pid" "$st/$id.attached" "$req/$id" "$st/$id".step.*; fi' EXIT
    trap 'exit 130' INT TERM HUP
    shown=""
    clear_step() {
      [ -n "$shown" ] && printf '\r\033[K'
      shown=""
    }
    say() { clear_step; printf '\033[2m[tako] %s\033[0m\r\n' "$*"; }
    # What Tako is doing now. Reads with the shell itself: this runs ten times a second.
    began=0
    step() {
      now=""
      [ -f "$st/$id.step.$nonce" ] && read -r now < "$st/$id.step.$nonce"
      [ -n "$now" ] || return 0
      now="$now... $((${SECONDS:-0} - began)) s"
      [ "$now" = "$shown" ] && return 0
      printf '\r\033[K\033[2m[tako] %s\033[0m' "$now"
      shown="$now"
    }
    # Lines typed for an agent that is gone are dropped, so only a fresh Return counts. Return is
    # the user asking, so it may start a stopped box.
    pause() {
      while read -r -t 1 _ 2>/dev/null; do :; done
      say "$1"
      read -r _ || exit 1
      may="${2:-start}"
      case "$1" in *"try again."*) again=1 ;; esac
    }
    # Notes from Tako, each shown once. The agent's screen covers them soon after; its timeline
    # in Tako keeps them, so nobody waits here for them to be read.
    notes() {
      for f in "$st/$id.note.$nonce".*; do
        [ -f "$f" ] || continue
        say "$(cat "$f")"
        rm -f "$f"
      done
    }
    attach() {
      printf '%s' "$$" > "$st/$id.attached"
      eval "$1"
      rc=$?
      rm -f "$st/$id.attached"
    }
    may=attach
    again=""
    [ "${2:-}" = start ] && may=start
    n=0
    delay=1
    use_ssh=0
    while :; do
      n=$((n + 1))
      nonce="$$-$n"
      rm -f "$st/$id".ready.* "$st/$id".error.* "$st/$id".lost.* "$st/$id".note.* "$st/$id".step.* "$st/$id.stopped"
      began=${SECONDS:-0}
      printf '%s %s %s\n' "$nonce" "$use_ssh" "$may" > "$req/$id.tmp" && mv "$req/$id.tmp" "$req/$id"
      if [ "$may" = replace ]; then say "Starting a new cloud box for this project..."; elif [ -n "$again" ]; then say "Trying again..."; elif [ "$n" -gt 1 ]; then say "Reattaching..."; elif [ "$may" = start ]; then say "Starting this project's cloud box..."; else say "Connecting to this project's cloud box..."; fi
      may=attach
      again=""
      # Tako takes the request away when it starts on it, and gives up by itself after an hour.
      # `i` counts tenths of a second: a running box answers within a few.
      i=0
      while [ ! -f "$st/$id.ready.$nonce" ] && [ ! -f "$st/$id.error.$nonce" ] && [ ! -f "$st/$id.lost.$nonce" ]; do
        [ "$i" -ge 600 ] && [ -f "$req/$id" ] && break
        [ "$i" -ge 39000 ] && break
        notes
        step
        if [ "$i" -lt 150 ]; then
          sleep 0.1
          i=$((i + 1))
        else
          sleep 0.5
          i=$((i + 5))
        fi
      done
      notes
      clear_step
      if [ -f "$st/$id.lost.$nonce" ]; then
        say "$(cat "$st/$id.lost.$nonce")"
        pause "Press Return to start a new, empty box, or close this terminal to leave it." replace
        continue
      fi
      if [ -f "$st/$id.error.$nonce" ]; then
        say "$(cat "$st/$id.error.$nonce")"
        pause "Press Return to try again."
        continue
      fi
      if [ ! -f "$st/$id.ready.$nonce" ]; then
        rm -f "$req/$id"
        pause "Tako didn't answer. Press Return to try again."
        continue
      fi
      TAKO_MOSH=""
      TAKO_SSH=""
      . "$st/$id.ready.$nonce"
      started=$(date +%s)
      if [ "$use_ssh" -eq 0 ] && [ -n "$TAKO_MOSH" ]; then
        attach "$TAKO_MOSH"
        # Where UDP doesn't get through, mosh gives up 20 s after ssh has signed in.
        if [ "$rc" -ne 0 ] && [ $(($(date +%s) - started)) -lt 30 ] && [ ! -f "$st/$id.stopped" ]; then
          use_ssh=1
          say "mosh couldn't connect (exit $rc); using ssh."
        fi
      elif [ -n "$TAKO_SSH" ]; then
        attach "$TAKO_SSH"
      else
        pause "No route to box $TAKO_BOX (no IPv6 for mosh, no IPv4 for ssh). Press Return to try again."
        continue
      fi
      # A transport that was killed leaves the terminal raw, and Return would never end a read.
      stty sane 2>/dev/null
      if [ -f "$st/$id.stopped" ]; then
        say "$(cat "$st/$id.stopped")"
        pause "Press Return to start it again."
        delay=1
        continue
      fi
      if [ "$rc" -eq 0 ]; then
        say "The agent ended, or this pane was detached from it."
        pause "Press Return to open it again."
        delay=1
        continue
      fi
      [ $(($(date +%s) - started)) -gt 60 ] && delay=1
      say "Connection lost (exit $rc). Reattaching in ${delay}s."
      sleep "$delay"
      delay=$((delay * 2))
      [ "$delay" -gt 30 ] && delay=30
    done
    """#

    // MARK: - Plan

    /// Decides where a session runs on the box. Fails with a message the pane shows.
    static func plan(for spec: LaunchSpec, resume: Bool, task: String?) -> Result<CloudSessionPlan, BoxError> {
        guard let info = GitInspector.query(expandTilde(spec.cwd)) else {
            return .failure(.command("Cloud runs git projects only: \(abbreviateHome(spec.cwd)) isn't a git repository"))
        }
        guard spec.forkOf == nil else { return .failure(.command("a conversation on a box can't be forked yet")) }
        let root = info.mainRoot
        let name = (root as NSString).lastPathComponent
        guard isSafePathPart(name) else { return .failure(.command("Cloud can't name a folder after \(name) yet")) }
        guard let origin = origin(of: root).flatMap(httpsCloneURL) else {
            return .failure(.command("Cloud clones the project from its origin remote, and \(abbreviateHome(root)) has none on GitHub over https"))
        }
        var plan = CloudSessionPlan(sessionID: spec.id.uuidString, tmuxSession: tmuxSession(for: spec.id),
                                    projectRoot: root, projectName: name, repoURL: origin, remoteDir: "",
                                    command: RemoteAgentCommand.line(for: spec, resume: resume, task: nil))
        if let task, !task.isEmpty { plan.firstCommand = RemoteAgentCommand.line(for: spec, resume: resume, task: task) }
        if resume { plan.firstStart = false }
        plan.box = spec.cloudBox.map(CloudProject.number(of:)).flatMap { $0 > 1 ? $0 : nil }
        plan.sessionEnv = spec.sessionEnv
        plan.localRoot = info.root
        plan.label = spec.label
        plan.kind = spec.kind
        plan.account = spec.account
        plan.channels = spec.kind == .claude && SessionStore.channelsEnabled
        let cwd = expandTilde(spec.cwd)
        if let name = spec.worktreeName, let branch = spec.worktreeBranch, isSafePathPart(name), isSafeRef(branch) {
            // Where Claude would make it, but made before Claude starts, so that this Mac's work
            // and env files are in it. The command goes in there by itself.
            plan.worktreePath = ".claude/worktrees/\(name)"
            if spec.kind != .claude { plan.remoteDir = ".claude/worktrees/\(name)" }
            plan.worktreeBranch = branch
            plan.worktreeBase = spec.baseBranch.flatMap { isSafeRef($0) ? $0 : nil }
        } else if spec.worktreeName == nil, let branch = spec.worktreeBranch {
            let folder = ((isTakoWorktree(cwd) ? cwd : branch) as NSString).lastPathComponent
            guard isSafePathPart(folder), isSafeRef(branch) else { return .failure(.command("Can't mirror worktree \(folder) on the box")) }
            plan.worktreePath = ".tako/worktrees/\(folder)"
            plan.worktreeBranch = branch
            plan.worktreeBase = spec.baseBranch.flatMap { isSafeRef($0) ? $0 : nil }
            plan.remoteDir = ".tako/worktrees/\(folder)"
        } else if spec.worktreeName == nil, case let work = realPath(cwd), work.hasPrefix(root + "/") {
            let relative = String(work.dropFirst(root.count + 1))
            if relative.split(separator: "/").allSatisfy({ isSafePathPart(String($0)) }) { plan.remoteDir = relative }
        }
        return .success(plan)
    }

    /// git reports real paths (/private/var/…); the spec may hold a symlinked one.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func tmuxSession(for id: UUID) -> String {
        "tako-" + id.uuidString.lowercased().prefix(8)
    }

    /// The https form of a remote, for cloning with a token: `git@github.com:o/r.git` and
    /// `ssh://git@github.com/o/r` become `https://github.com/o/r.git`.
    static func httpsCloneURL(_ remote: String) -> String? {
        var value = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("git@"), let colon = value.firstIndex(of: ":") {
            value = "https://" + value[value.index(value.startIndex, offsetBy: 4)..<colon] + "/" + value[value.index(after: colon)...]
        } else if value.hasPrefix("ssh://") {
            var rest = value.dropFirst("ssh://".count)
            if let at = rest.firstIndex(of: "@") { rest = rest[rest.index(after: at)...] }
            value = "https://" + rest
        }
        guard value.hasPrefix("https://"), !value.contains(" "), !value.contains("'"), !value.contains("\"") else { return nil }
        // A token in the remote is the Mac's business; the box gets its own through GH_TOKEN.
        if let at = value.firstIndex(of: "@"), let slash = value.dropFirst(8).firstIndex(of: "/"), at < slash {
            value = "https://" + value[value.index(after: at)...]
        }
        return value.hasSuffix(".git") ? value : value + ".git"
    }

    static func isSafePathPart(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }

    static func isSafeRef(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9._/-]+$", options: .regularExpression) != nil && !value.contains("..")
    }
}

/// The agent command run inside the box's tmux session. Phase 1 runs the plain CLI; the bridge
/// (phase 2) swaps `executable` for Tako's Linux wrapper (`~/.tako/bin/<cli>`), which adds the
/// hooks and MCP pointed at the bridge port. That is the only line to change.
enum RemoteAgentCommand {
    /// The box's wrapper for the CLI (RemoteAgentConfig), which adds Tako's hooks and MCP.
    static func executable(for adapter: AgentAdapter) -> String { "\"$HOME\"/.tako/bin/" + adapter.command }

    /// Resume is decided on the box, where the conversation lives: Claude resumes its session
    /// id if the box has that conversation, else starts it under that id.
    static func line(for spec: LaunchSpec, resume: Bool, task: String?, requireResume: Bool = false) -> String {
        guard let adapter = spec.kind.adapter else { return "exec ${SHELL:-sh} -l" }
        let cli = executable(for: adapter)
        let options = (spec.options?.arguments(for: spec.kind) ?? []).map { " " + shellQuote($0) }.joined()
        let extra = spec.command.map { " " + $0 } ?? ""
        let prompt = task.flatMap { $0.isEmpty ? nil : " -- " + shellQuote($0) } ?? ""
        if adapter.assignsSessionID, let id = spec.agentSessionId, isSafeIdentifier(id) {
            let name = " --name \(shellQuote(spec.label))"
            if requireResume {
                guard let folder = spec.worktreeName, CloudTransport.isSafePathPart(folder) else { return "exit 1" }
                return "cd .claude/worktrees/" + shellQuote(folder) + " || exit 1\n"
                    + "exec \(cli)\(name) --resume \(shellQuote(id))\(options)\(extra)"
            }
            // In the worktree Tako made for it; Claude makes its own where there is none.
            let worktree = spec.worktreeName.map { name in
                let folder = ".claude/worktrees/\(shellQuote(name))"
                return "[ -d \(folder) ] && cd \(folder) || set -- --worktree \(shellQuote(name))\n  "
            } ?? ""
            let enter = spec.worktreeName.map { "[ -d .claude/worktrees/\(shellQuote($0)) ] && cd .claude/worktrees/\(shellQuote($0))\n  " } ?? ""
            return """
            if ls "$HOME"/.claude/projects/*/\(id).jsonl >/dev/null 2>&1; then
              \(enter)exec \(cli)\(name) --resume \(shellQuote(id))\(options)\(extra)
            else
              \(worktree)exec \(cli)\(name) --session-id \(shellQuote(id))\(worktree.isEmpty ? "" : " \"$@\"")\(options)\(extra)\(prompt)
            fi
            """
        }
        if spec.kind == .agy {
            // agy takes a starting prompt only with -i, and resumes by conversation id.
            if resume, let id = spec.agentSessionId, isSafeIdentifier(id) {
                return "exec \(cli) --conversation \(shellQuote(id))\(options)\(extra)"
            }
            let task = prompt.isEmpty ? "" : " -i " + String(prompt.dropFirst(" -- ".count))
            return "exec \(cli)\(options)\(extra)\(task)"
        }
        if resume, let thread = spec.agentSessionId, isSafeIdentifier(thread) {
            let directory = spec.worktreeName == nil ? "" : " --cd \"$PWD\""
            return "exec \(cli) resume\(directory) \(shellQuote(thread))\(options)\(extra)"
        }
        return "exec \(cli)\(options)\(extra)\(prompt)"
    }
}
