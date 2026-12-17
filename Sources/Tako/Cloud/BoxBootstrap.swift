import Foundation

/// The one script Tako runs on a box before a pane attaches, through boat's command API (its
/// `env` and `stdin` are not kept in the box's history, so tokens pass that way and never land
/// on disk). Every step checks before it acts, so running it on each attach is cheap:
/// - once per box (marker `~/.tako/bootstrap-v<version>`): tmux.conf, mosh, git's GitHub
///   credential helper (it reads `GH_TOKEN` from the agent's env);
/// - once per boot (a marker in /dev/shm): the firewall opening for mosh's UDP ports;
/// - once per project: the clone at ~/work/<repo>;
/// - once per agent: its git worktree (Tako-made ones; Claude makes its own) and its tmux
///   session, whose launcher reads the secrets from a RAM file it deletes.
enum BoxBootstrap {
    /// Bump when the once-per-box part changes; boxes rerun it on their next attach.
    static let version = 1
    static let moshPorts = "60000:60100"

    static let tmuxConf = """
    set -sg escape-time 0
    set -g status off
    set -g mouse on
    set -g default-terminal "tmux-256color"
    """

    /// Secrets passed to the agent's session, in this order, when present.
    static let secretNames = ["CLAUDE_CODE_OAUTH_TOKEN", "GH_TOKEN"]

    /// Reads TAKO_* variables (see `environment`) and the launcher on stdin.
    static var script: String {
        """
        #!/bin/sh
        fail() { echo "$*" >&2; exit 1; }
        shm="${TAKO_SHM_DIR:-/dev/shm}"
        mark="$HOME/.tako/bootstrap-v\(version)"
        mkdir -p "$HOME/.tako/sessions" "$HOME/work" || fail "can't create ~/.tako on the box"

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
          if [ -n "${GH_TOKEN:-}" ]; then
            auth=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\\n')
            GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader \\
              GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" git clone -q "$TAKO_REPO_URL" "$repo" 2>&1 >/dev/null \\
              || fail "git clone $TAKO_REPO_URL failed"
          else
            git clone -q "$TAKO_REPO_URL" "$repo" >/dev/null 2>&1 || fail "git clone $TAKO_REPO_URL failed (no GitHub token: run gh auth login on the Mac)"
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
        \(secretNames.map { "if [ -n \"${\($0):-}\" ]; then printf \"export \($0)='%s'\\n\" \"$\($0)\" >> \"$env_file\"; fi" }.joined(separator: "\n"))
        env \(secretNames.map { "-u \($0)" }.joined(separator: " ")) tmux new-session -d -s "$s" -x 200 -y 50 "sh $launcher" || fail "tmux new-session failed"
        echo created
        """
    }

    /// The variables the script reads. Secrets are included only when they are plain tokens.
    static func environment(for plan: CloudSessionPlan, secrets: [String: String]) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_REPO_URL": plan.repoURL, "TAKO_SESSION": plan.tmuxSession]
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

    /// The tmux session's command, written on the box: picks up the secrets, deletes their file,
    /// and runs the agent in its folder. A clean exit of the agent ends the session.
    static func launcher(for plan: CloudSessionPlan) -> String {
        let dir = plan.remoteDir.isEmpty ? "" : "/" + plan.remoteDir
        return """
        #!/bin/sh
        f="${TAKO_SHM_DIR:-/dev/shm}/tako-\(plan.tmuxSession).env"
        [ -f "$f" ] && . "$f"
        rm -f "$f"
        cd "$HOME/work/\(plan.projectName)\(dir)" || { echo "[tako] no folder $HOME/work/\(plan.projectName)\(dir) on the box"; sleep 30; exit 1; }
        \(plan.firstCommand ?? plan.command)

        """
    }
}
