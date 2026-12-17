import Foundation

/// The one script Tako runs on a box before a pane attaches, through boat's command API (its
/// `env` and `stdin` are not kept in the box's history, so tokens pass that way and never land
/// on disk). Every step checks before it acts, so running it on each attach is cheap:
/// - every time: the bridge's files (RemoteAgentConfig: the `ht` shim, the agent wrappers,
///   their settings), and Tako's server in agy's MCP config when agy is set up;
/// - once per box (marker `~/.tako/bootstrap-v<version>`): tmux.conf, mosh, git's GitHub
///   credential helper (it reads `GH_TOKEN` from the agent's env), sshd keepalives (so a
///   bridge tunnel left by a Mac that went away frees its port within a minute);
/// - once per boot (a marker in /dev/shm): the firewall opening for mosh's UDP ports;
/// - once per project: the clone at ~/work/<repo>;
/// - once per agent: its git worktree (Tako-made ones; Claude makes its own) and its tmux
///   session, whose launcher reads the secrets and the bridge variables from a RAM file it
///   deletes.
enum BoxBootstrap {
    /// Bump when the once-per-box part changes; boxes rerun it on their next attach.
    static let version = 2
    static let moshPorts = "60000:60100"

    static let tmuxConf = """
    set -sg escape-time 0
    set -g status off
    set -g mouse on
    set -g default-terminal "tmux-256color"
    """

    /// Secrets passed to the agent's session, in this order, when present.
    static let secretNames = ["CLAUDE_CODE_OAUTH_TOKEN", "GH_TOKEN"]

    /// The session's bridge variables (see `bridgeEnvironment`), also passed in its env file.
    static let bridgeNames = ["HT_SESSION_ID", "HT_HOOK_TOKEN", "HT_LABEL", "TAKO_BRIDGE_PORT", "HT_CHANNELS"]

    /// What the env file carries into the agent's session.
    static var exportedNames: [String] { secretNames + bridgeNames }

    /// Single-quotes a value for the env file.
    private static let quoteFunction = #"q() { printf '%s' "$1" | sed "s/'/'\\\\''/g"; }"#

    static var script: String { script(files: []) }

    /// Reads TAKO_* variables (see `environment`) and the launcher on stdin; writes `files` first.
    static func script(files: [RemoteAgentConfig.File]) -> String {
        """
        #!/bin/sh
        fail() { echo "$*" >&2; exit 1; }
        \(quoteFunction)
        shm="${TAKO_SHM_DIR:-/dev/shm}"
        mark="$HOME/.tako/bootstrap-v\(version)"
        mkdir -p "$HOME/.tako/sessions" "$HOME/work" || fail "can't create ~/.tako on the box"
        if [ -n "${TAKO_HOME:-}" ] && [ "$HOME" != "$TAKO_HOME" ]; then fail "the box's home is $HOME, not $TAKO_HOME"; fi
        \(install(files))
        gem="$HOME/.gemini/config/mcp_config.json"
        if [ -d "$HOME/.gemini" ] && [ -f "$HOME/.tako/agy-mcp.json" ] && ! grep -q '"tako"' "$gem" 2>/dev/null; then
          if [ ! -s "$gem" ]; then
            mkdir -p "$HOME/.gemini/config" && cp "$HOME/.tako/agy-mcp.json" "$gem"
          elif command -v python3 >/dev/null 2>&1; then
            python3 -c 'import json,sys; p,o=sys.argv[1:]; c=json.load(open(p)); c.setdefault("mcpServers",{}).setdefault("tako",json.load(open(o))["mcpServers"]["tako"]); json.dump(c,open(p,"w"),indent=2)' "$gem" "$HOME/.tako/agy-mcp.json"
          fi
        fi

        if [ ! -f "$mark" ]; then
          cat > "$HOME/.tmux.conf" <<'TAKO_TMUX'
        \(tmuxConf)
        TAKO_TMUX
          tmux source-file "$HOME/.tmux.conf" >/dev/null 2>&1
          if ! command -v mosh-server >/dev/null 2>&1; then
            sudo -n apt-get update -qq >/dev/null 2>&1
            sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mosh >/dev/null 2>&1 || fail "installing mosh on the box failed"
          fi
          git config --global credential.https://github.com.helper '!gh auth git-credential' || fail "git config failed"
          if [ -d /etc/ssh/sshd_config.d ] && [ ! -f /etc/ssh/sshd_config.d/tako.conf ]; then
            printf 'ClientAliveInterval 15\\nClientAliveCountMax 3\\n' | sudo -n tee /etc/ssh/sshd_config.d/tako.conf >/dev/null 2>&1 \
              && { sudo -n systemctl reload ssh >/dev/null 2>&1 || sudo -n systemctl reload sshd >/dev/null 2>&1; }
          fi
          touch "$mark"
          echo bootstrapped
        fi

        if [ ! -f "$shm/tako-firewall" ]; then
          if command -v ufw >/dev/null 2>&1; then
            sudo -n ufw allow \(moshPorts)/udp >/dev/null 2>&1 || fail "opening UDP \(moshPorts) for mosh failed"
          fi
          touch "$shm/tako-firewall"
        fi

        repo="$HOME/work/$TAKO_REPO_NAME"
        if [ ! -d "$repo/.git" ]; then
          export GIT_TERMINAL_PROMPT=0
          if [ -n "${GH_TOKEN:-}" ]; then
            auth=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\\n')
            GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader \\
              GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" git clone -q "$TAKO_REPO_URL" "$repo" 2>&1 >/dev/null \\
              || fail "git clone $TAKO_REPO_URL failed with this Mac's GitHub sign-in"
          else
            git clone -q "$TAKO_REPO_URL" "$repo" >/dev/null 2>&1 || fail "git clone $TAKO_REPO_URL failed. If it is private, turn on '\(CloudSettings.githubTitle)' in the Run menu (it uses gh's sign-in on this Mac)"
          fi
          echo cloned
        fi

        if [ -n "${TAKO_WT_PATH:-}" ] && [ ! -d "$repo/$TAKO_WT_PATH" ]; then
          cd "$repo" || fail "no clone at $repo"
          git fetch -q origin >/dev/null 2>&1
          base=HEAD
          if [ -n "${TAKO_WT_BASE:-}" ] && git rev-parse -q --verify "origin/$TAKO_WT_BASE" >/dev/null 2>&1; then base="origin/$TAKO_WT_BASE"; fi
          if git rev-parse -q --verify "refs/heads/$TAKO_WT_BRANCH" >/dev/null 2>&1; then
            git worktree add -q "$TAKO_WT_PATH" "$TAKO_WT_BRANCH" >/dev/null 2>&1 || fail "git worktree add $TAKO_WT_PATH failed"
          else
            git worktree add -q -b "$TAKO_WT_BRANCH" "$TAKO_WT_PATH" "$base" >/dev/null 2>&1 || fail "git worktree add $TAKO_WT_PATH failed"
          fi
          echo worktree
        fi

        s="$TAKO_SESSION"
        if tmux has-session -t "=$s" 2>/dev/null; then
          cat >/dev/null
          echo attached
          exit 0
        fi
        launcher="$HOME/.tako/sessions/$s.sh"
        cat > "$launcher" || fail "can't write the launcher"
        env_file="$shm/tako-$s.env"
        ( umask 077; : > "$env_file" ) || fail "can't write $env_file"
        \(exportedNames.map { "if [ -n \"${\($0):-}\" ]; then printf \"export \($0)='%s'\\n\" \"$(q \"$\($0)\")\" >> \"$env_file\"; fi" }.joined(separator: "\n"))
        env \(exportedNames.map { "-u \($0)" }.joined(separator: " ")) tmux new-session -d -s "$s" -x 200 -y 50 "sh $launcher" || fail "tmux new-session failed"
        echo created
        """
    }

    /// Writes each file atomically (base64, so no content can end a heredoc early).
    static func install(_ files: [RemoteAgentConfig.File]) -> String {
        files.map { file in
            let dir = (file.path as NSString).deletingLastPathComponent
            let tmp = file.path + ".tako-tmp"
            let data = Data(file.contents.utf8).base64EncodedString()
            return "mkdir -p \(shellQuote(dir)) && printf '%s' '\(data)' | base64 -d > \(shellQuote(tmp)) && chmod \(file.executable ? "755" : "644") \(shellQuote(tmp))"
                + " && mv -f \(shellQuote(tmp)) \(shellQuote(file.path)) || fail \(shellQuote("can't write " + file.path))"
        }.joined(separator: "\n")
    }

    /// The session's bridge variables: who it is to Tako, its token, and where the tunnel ends.
    static func bridgeEnvironment(for plan: CloudSessionPlan, token: String, port: UInt16) -> [String: String] {
        var env = ["HT_SESSION_ID": plan.sessionID, "HT_HOOK_TOKEN": token, "TAKO_BRIDGE_PORT": String(port)]
        if let label = plan.label, !label.isEmpty { env["HT_LABEL"] = label }
        if plan.channels == true { env["HT_CHANNELS"] = "1" }
        return env
    }

    /// The variables the script reads. Secrets are included only when they are plain tokens.
    static func environment(for plan: CloudSessionPlan, secrets: [String: String], bridge: [String: String] = [:],
                            home: String? = nil) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_REPO_URL": plan.repoURL, "TAKO_SESSION": plan.tmuxSession]
        if let home { env["TAKO_HOME"] = home }
        for name in bridgeNames { if let value = bridge[name] { env[name] = value } }
        if let path = plan.worktreePath, let branch = plan.worktreeBranch {
            env["TAKO_WT_PATH"] = path
            env["TAKO_WT_BRANCH"] = branch
            if let base = plan.worktreeBase { env["TAKO_WT_BASE"] = base }
        }
        for name in secretNames {
            if let value = secrets[name], Vault.isPlainToken(value) { env[name] = value }
        }
        return env
    }

    /// The tmux session's command, written on the box: picks up the secrets and bridge variables,
    /// deletes their file, waits briefly for the bridge, and runs the agent in its folder. A clean exit of the agent ends the session.
    static func launcher(for plan: CloudSessionPlan) -> String {
        let dir = plan.remoteDir.isEmpty ? "" : "/" + plan.remoteDir
        return """
        #!/bin/sh
        f="${TAKO_SHM_DIR:-/dev/shm}/tako-\(plan.tmuxSession).env"
        [ -f "$f" ] && . "$f"
        rm -f "$f"
        # The bridge tunnel comes up beside the first attach: give it a moment, so the agent's
        # first hooks reach Tako (any HTTP answer, even 401, means it's there).
        if [ -n "${TAKO_BRIDGE_PORT:-}" ]; then
          i=0
          while [ $i -lt 20 ] && ! curl -s -m 1 -o /dev/null "http://127.0.0.1:$TAKO_BRIDGE_PORT/" 2>/dev/null; do sleep 0.5; i=$((i + 1)); done
        fi
        cd "$HOME/work/\(plan.projectName)\(dir)" || { echo "[tako] no folder $HOME/work/\(plan.projectName)\(dir) on the box"; sleep 30; exit 1; }
        \(plan.firstCommand ?? plan.command)

        """
    }
}
