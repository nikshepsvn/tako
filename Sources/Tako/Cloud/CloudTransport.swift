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
    /// Tako-made worktrees (Codex): created on the box at this path relative to the clone.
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

    var project: CloudProject { CloudProject(root: projectRoot, name: projectName) }
}

/// Builds the pane's side of a cloud session: the ssh config and the mosh/ssh lines that
/// attach to the agent's tmux session, and the local attach loop that runs them.
enum CloudTransport {
    static var keyPath: String { expandTilde("~/.ssh/ascii_box_ed25519") }
    static let moshPorts = BoxBootstrap.moshPorts

    static func publicKey() -> String? {
        (try? String(contentsOfFile: keyPath + ".pub", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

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
    static func moshCommand(endpoint: BoxEndpoint, session: String, configPath: String) -> String? {
        guard endpoint.ipv6 != nil else { return nil }
        let ssh = "ssh -F \(shellQuote(configPath))"
        return "TERM=xterm-256color mosh --predict=always -p \(moshPorts) --ssh=\(shellQuote(ssh)) "
            + "\(endpoint.hostKeyAlias) -- tmux attach -t =\(session)"
    }

    /// ssh through boat's IPv4 NAT port, for Macs with no IPv6 route or where UDP is blocked.
    static func sshCommand(endpoint: BoxEndpoint, session: String, configPath: String) -> String? {
        guard endpoint.host4 != nil else { return nil }
        return "TERM=xterm-256color ssh -F \(shellQuote(configPath)) -tt \(endpoint.hostKeyAlias)-4 "
            + shellQuote("tmux attach -t =\(session)")
    }

    /// The answer to one attach request, sourced by the attach loop.
    static func readyFile(endpoint: BoxEndpoint, session: String, configPath: String, forceSSH: Bool) -> String {
        let mosh = forceSSH ? nil : moshCommand(endpoint: endpoint, session: session, configPath: configPath)
        let ssh = sshCommand(endpoint: endpoint, session: session, configPath: configPath)
        return "TAKO_BOX=\(shellQuote(endpoint.boxID))\nTAKO_MOSH=\(shellQuote(mosh ?? ""))\nTAKO_SSH=\(shellQuote(ssh ?? ""))\n"
    }

    /// The line typed into the pane's shell.
    static func launchLine(scriptPath: String, sessionID: String) -> String {
        "\(shellQuote(scriptPath)) \(sessionID)\n"
    }

    /// The local attach loop (POSIX sh). It asks Tako for the box by dropping a request file,
    /// waits for Tako's answer (`<id>.ready.<nonce>` or `<id>.error.<nonce>`), attaches, and on
    /// an unexpected exit says so on one line and asks again with backoff: tmux keeps the agent
    /// alive meanwhile. A clean exit (the agent ended its tmux session) ends the pane.
    static let attachScript = #"""
    #!/bin/sh
    # Tako cloud pane, written by Tako on every launch: do not edit.
    id="$1"
    dir=$(cd "$(dirname "$0")" && pwd)
    st="$dir/sessions"
    req="$dir/requests"
    mkdir -p "$st" "$req"
    echo $$ > "$st/$id.pid"
    trap 'rm -f "$st/$id.pid" "$req/$id"' EXIT
    trap 'exit 130' INT TERM HUP
    say() { printf '\033[2m[tako] %s\033[0m\r\n' "$*"; }
    pause() { say "$1"; read -r _ || exit 1; }
    n=0
    delay=1
    use_ssh=0
    while :; do
      n=$((n + 1))
      nonce="$$-$n"
      rm -f "$st/$id".ready.* "$st/$id".error.* "$st/$id.stopped"
      printf '%s %s\n' "$nonce" "$use_ssh" > "$req/$id.tmp" && mv "$req/$id.tmp" "$req/$id"
      if [ "$n" -eq 1 ]; then say "Starting this project's cloud box..."; else say "Reattaching..."; fi
      i=0
      while [ ! -f "$st/$id.ready.$nonce" ] && [ ! -f "$st/$id.error.$nonce" ] && [ "$i" -lt 1200 ]; do
        sleep 0.5
        i=$((i + 1))
      done
      if [ -f "$st/$id.error.$nonce" ]; then
        say "$(cat "$st/$id.error.$nonce")"
        pause "Press Return to try again."
        continue
      fi
      if [ ! -f "$st/$id.ready.$nonce" ]; then
        pause "Tako didn't answer in 10 minutes. Press Return to try again."
        continue
      fi
      TAKO_MOSH=""
      TAKO_SSH=""
      . "$st/$id.ready.$nonce"
      started=$(date +%s)
      if [ "$use_ssh" -eq 0 ] && [ -n "$TAKO_MOSH" ]; then
        eval "$TAKO_MOSH"
        rc=$?
        if [ "$rc" -ne 0 ] && [ $(($(date +%s) - started)) -lt 20 ] && [ ! -f "$st/$id.stopped" ]; then
          use_ssh=1
          say "mosh couldn't connect (exit $rc); using ssh."
        fi
      elif [ -n "$TAKO_SSH" ]; then
        eval "$TAKO_SSH"
        rc=$?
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
      [ "$rc" -eq 0 ] && exit 0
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
        guard let info = GitInspector.query(spec.workPath) ?? GitInspector.query(expandTilde(spec.cwd)) else {
            return .failure(.command("Cloud runs git projects only: \(abbreviateHome(spec.cwd)) isn't a git repository"))
        }
        let root = info.mainRoot
        let name = (root as NSString).lastPathComponent
        guard isSafePathPart(name) else { return .failure(.command("Cloud can't name a folder after \(name) yet")) }
        guard let origin = runGit(["-C", root, "remote", "get-url", "origin"]).flatMap(httpsCloneURL) else {
            return .failure(.command("Cloud clones the project from its origin remote, and \(abbreviateHome(root)) has none on GitHub over https"))
        }
        var plan = CloudSessionPlan(sessionID: spec.id.uuidString, tmuxSession: tmuxSession(for: spec.id),
                                    projectRoot: root, projectName: name, repoURL: origin, remoteDir: "",
                                    command: RemoteAgentCommand.line(for: spec, resume: resume, task: nil))
        if let task, !task.isEmpty { plan.firstCommand = RemoteAgentCommand.line(for: spec, resume: resume, task: task) }
        plan.label = spec.label
        plan.channels = spec.kind == .claude && SessionStore.channelsEnabled
        let tako = ControlPaths.supportDirectory.appendingPathComponent("worktrees").path + "/"
        if spec.worktreeName == nil, let branch = spec.worktreeBranch, expandTilde(spec.cwd).hasPrefix(tako) {
            let folder = (expandTilde(spec.cwd) as NSString).lastPathComponent
            guard isSafePathPart(folder), isSafeRef(branch) else { return .failure(.command("Can't mirror worktree \(folder) on the box")) }
            plan.worktreePath = ".tako/worktrees/\(folder)"
            plan.worktreeBranch = branch
            plan.worktreeBase = spec.baseBranch.flatMap { isSafeRef($0) ? $0 : nil }
            plan.remoteDir = ".tako/worktrees/\(folder)"
        } else if spec.worktreeName == nil, case let work = realPath(spec.workPath), work.hasPrefix(root + "/") {
            let relative = String(work.dropFirst(root.count + 1))
            if relative.split(separator: "/").allSatisfy({ isSafePathPart(String($0)) }) { plan.remoteDir = relative }
        }
        return .success(plan)
    }

    /// git reports real paths (/private/var/…); the spec may hold a symlinked one.
    private static func realPath(_ path: String) -> String {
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
    static func line(for spec: LaunchSpec, resume: Bool, task: String?) -> String {
        guard let adapter = spec.kind.adapter else { return "exec ${SHELL:-sh} -l" }
        let cli = executable(for: adapter)
        let options = (spec.options?.arguments(for: spec.kind) ?? []).map { " " + shellQuote($0) }.joined()
        let extra = spec.command.map { " " + $0 } ?? ""
        let prompt = task.flatMap { $0.isEmpty ? nil : " -- " + shellQuote($0) } ?? ""
        if adapter.assignsSessionID, let id = spec.agentSessionId, isSafeIdentifier(id) {
            let name = " --name \(shellQuote(spec.label))"
            let worktree = spec.worktreeName.map { " --worktree \(shellQuote($0))" } ?? ""
            let enter = spec.worktreeName.map { "[ -d .claude/worktrees/\(shellQuote($0)) ] && cd .claude/worktrees/\(shellQuote($0))\n  " } ?? ""
            return """
            if ls "$HOME"/.claude/projects/*/\(id).jsonl >/dev/null 2>&1; then
              \(enter)exec \(cli)\(name) --resume \(shellQuote(id))\(options)\(extra)
            else
              exec \(cli)\(name) --session-id \(shellQuote(id))\(worktree)\(options)\(extra)\(prompt)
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
            return "exec \(cli) resume \(shellQuote(thread))\(options)\(extra)"
        }
        return "exec \(cli)\(options)\(extra)\(prompt)"
    }
}
