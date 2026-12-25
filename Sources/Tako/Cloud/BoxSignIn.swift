import Foundation

/// How one agent signs in on its box, and the parts of the scripts that see to it.
///
/// A sign-in sent from this Mac is only ever in the box's memory (/dev/shm), never on its disk.
/// Stopping a box doesn't erase it: boat keeps the machine for some minutes, and one that comes back
/// in that time has its memory and its agents. So Tako takes it off before it stops a box.
///
/// Codex reads it from a file: `CODEX_HOME` is a folder per account whose `auth.json` points into memory and whose conversations and config are the box's
/// own `~/.codex`, so an agent moved to another account finds its conversation. Claude's is in the
/// agent's environment. Box logins last until the box stops. For
/// Claude and Codex in a folder per account, so one account never runs on another's sign-in.
///
/// There is no field for a refresh token: with one, a box could outlive the Mac's sign-in, and the
/// two would sign each other out (a refresh token works once).
struct BoxSignIn: Equatable, Sendable {
    enum Way: Equatable, Sendable {
        /// This Mac's: a Codex access token or API key, or a Claude token.
        case sent
        /// The box's own, made there by the user.
        case box
    }

    var kind: SessionKind
    var account: String
    var way: Way
    var secret: Secret?
    /// Whose ChatGPT workspace the Codex token is for; nil for an API key.
    var codexWorkspace: String?
    /// When the secret stops working by itself.
    var expires: Date?
    /// The box's own sign-in was refused: ask again although there is one.
    var signInAgain = false

    /// Also the file's name in memory, and the user-visible id of an account is a safe path part.
    var name: String { "\(kind.rawValue)-\(account)" }

    /// Relative to the box's home. The default account signed in on the box is plain `~/.codex`.
    var codexHome: String? {
        guard kind == .codex else { return nil }
        if way == .sent { return ".tako/accounts/codex/\(account)" }
        return account == AgentAccount.defaultID ? nil : ".tako/accounts/codex-box/\(account)"
    }

    /// Only where the box signs in: a token in the environment needs no folder of its own.
    var claudeHome: String? {
        kind == .claude && way == .box && account != AgentAccount.defaultID ? ".tako/accounts/claude-box/\(account)" : nil
    }

    /// What the launcher needs to know, beside the secrets.
    static let sessionNames = ["CODEX_HOME", "CLAUDE_CONFIG_DIR", "TAKO_SIGNIN", "TAKO_LOGIN"]

    /// The scripts' variables. A value that isn't a plain token is left out rather than quoted.
    var environment: [String: String] {
        guard CloudTransport.isSafePathPart(account) else { return [:] }
        var env: [String: String] = [:]
        if let codexHome { env["TAKO_CODEX_HOME"] = codexHome }
        if let claudeHome { env["TAKO_CLAUDE_HOME"] = claudeHome }
        if way == .box {
            env["TAKO_LOGIN"] = kind.rawValue + (signInAgain ? "-again" : "")
        } else if kind != .claude {
            env["TAKO_SIGNIN"] = name
        }
        guard way == .sent, let value = secret?.value, Vault.isPlainToken(value) else { return env }
        switch (kind, codexWorkspace) {
        case (.claude, _): env["CLAUDE_CODE_OAUTH_TOKEN"] = value
        case (.codex, let workspace?) where Vault.isPlainToken(workspace):
            env["TAKO_CODEX_TOKEN"] = value
            env["TAKO_CODEX_WORKSPACE"] = workspace
        case (.codex, nil): env["TAKO_CODEX_KEY"] = value
        default: break
        }
        return env
    }

    // MARK: - On the box

    /// `sign_dir`, and one lock for it: agents start, end and get new tokens at the same time.
    static let prelude = #"""
    sign_dir="${TAKO_SHM_DIR:-/dev/shm}/tako-signin"
    sign_lock() { ( umask 077; mkdir -p "$sign_dir" ) || return 1; exec 7>"$sign_dir/lock"; flock -w 20 7; }
    # The last agent of an account to end takes the account's sign-in with it.
    sign_release() {
      sign_lock || return 1
      for used in "$sign_dir"/*.used; do
        [ -e "$used/$1" ] || continue
        rm -f "$used/$1"
        rmdir "$used" 2>/dev/null && rm -f "${used%.used}.json"
      done
      exec 7>&-
    }
    """#

    /// Codex's own file, with the access token also where the identity goes (Codex reads only the
    /// plan and email from that) and nothing to refresh with. Moved into place whole: a running
    /// Codex reads it again before the old token ends, and when one is refused.
    private static let write = #"""
    sign_write() {
      sign_file="$sign_dir/$TAKO_SIGNIN.json"
      sign_new="$sign_dir/.$TAKO_SIGNIN.$$"
      if [ -n "${TAKO_CODEX_TOKEN:-}" ]; then
        ( umask 077; printf '{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"id_token":"%s","access_token":"%s","refresh_token":"","account_id":"%s"},"last_refresh":"%s"}\n' \
          "$TAKO_CODEX_TOKEN" "$TAKO_CODEX_TOKEN" "$TAKO_CODEX_WORKSPACE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$sign_new" )
      elif [ -n "${TAKO_CODEX_KEY:-}" ]; then
        ( umask 077; printf '{"auth_mode":"apikey","OPENAI_API_KEY":"%s"}\n' "$TAKO_CODEX_KEY" > "$sign_new" )
      else
        return 0
      fi && mv -f "$sign_new" "$sign_file"
    }
    """#

    /// Validate the approved Codex sign-in before project upload. A private RAM folder
    /// keeps this probe independent of other sessions using the same account.
    static let probeCodex = write + "\n" + #"""
    umask 077
    sign_dir=$(mktemp -d "${TAKO_SHM_DIR:-/dev/shm}/tako-login-check.XXXXXXXX") || exit 1
    trap 'rm -rf "$sign_dir"' EXIT
    trap 'exit 1' HUP INT TERM
    TAKO_SIGNIN=auth
    sign_write && [ -s "$sign_dir/auth.json" ] || exit 1
    unset TAKO_CODEX_HOME TAKO_CODEX_TOKEN TAKO_CODEX_KEY TAKO_CODEX_WORKSPACE
    export CODEX_HOME="$sign_dir"
    """#

    /// In the setup script, before it looks whether the agent runs: an agent already running gets
    /// the newest token too. Expects `fail`, `$shm` and `$s`. The secrets are gone from the
    /// environment after it.
    static let setup = """
    \(prelude)
    \(write)
    \(replace)
    \(#"""
    if [ -n "${TAKO_CODEX_HOME:-}" ]; then
      CODEX_HOME="$HOME/$TAKO_CODEX_HOME"
      export CODEX_HOME
      mkdir -p "$CODEX_HOME" || fail "can't create $CODEX_HOME"
      for item in prompts skills rules sessions archived_sessions config.toml AGENTS.md AGENTS.override.md history.jsonl; do
        case "$item" in *.*) ;; *) mkdir -p "$HOME/.codex/$item" ;; esac
        [ -e "$CODEX_HOME/$item" ] || [ -L "$CODEX_HOME/$item" ] || ln -s "$HOME/.codex/$item" "$CODEX_HOME/$item"
      done
    fi
    if [ -n "${TAKO_SIGNIN:-}" ]; then
      sign_lock || fail "can't keep the sign-in in the box's memory"
      mkdir -p "$sign_dir/$TAKO_SIGNIN.used" && : > "$sign_dir/$TAKO_SIGNIN.used/$s" && sign_write || fail "can't keep the sign-in in the box's memory"
      ln -sfn "$sign_dir/$TAKO_SIGNIN.json" "$CODEX_HOME/auth.json" || fail "can't sign Codex in on the box"
      exec 7>&-
    fi
    unset TAKO_CODEX_TOKEN TAKO_CODEX_KEY
    claude_state="$HOME/.claude.json"
    if [ -n "${TAKO_CLAUDE_HOME:-}" ]; then
      CLAUDE_CONFIG_DIR="$HOME/$TAKO_CLAUDE_HOME"
      export CLAUDE_CONFIG_DIR
      ( umask 077; mkdir -p "$CLAUDE_CONFIG_DIR" ) || fail "can't create $CLAUDE_CONFIG_DIR"
      claude_state="$CLAUDE_CONFIG_DIR/.claude.json"
      for item in projects plugins skills agents commands rules settings.json CLAUDE.md; do
        case "$item" in *.*) ;; *) mkdir -p "$HOME/.claude/$item" ;; esac
        [ -e "$CLAUDE_CONFIG_DIR/$item" ] || [ -L "$CLAUDE_CONFIG_DIR/$item" ] || ln -s "$HOME/.claude/$item" "$CLAUDE_CONFIG_DIR/$item"
      done
    fi
    # Signed in but with no first run behind it, Claude would still show its welcome steps.
    case "${CLAUDE_CODE_OAUTH_TOKEN:+token}${TAKO_LOGIN:-}" in token*|claude*) claude_new=1 ;; *) claude_new= ;; esac
    if [ -n "$claude_new" ] && ! grep -q '"hasCompletedOnboarding"' "$claude_state" 2>/dev/null; then
      if [ ! -s "$claude_state" ]; then
        printf '{"hasCompletedOnboarding": true}\n' > "$claude_state"
      elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,os,sys; p=sys.argv[1]; c=json.load(open(p)); c["hasCompletedOnboarding"]=True; t=p+".tako-tmp"; json.dump(c,open(t,"w"),indent=2); os.replace(t,p)' "$claude_state" 2>/dev/null
      fi
    fi
    """#)
    """

    /// Ends the agent that runs, once per `TAKO_REPLACE` (the script may be sent twice), and waits
    /// for it: its last words belong in the conversation the next one opens.
    private static let replace = #"""
    if [ -n "${TAKO_REPLACE:-}" ] && [ "$(cat "$shm/tako-$s.replaced" 2>/dev/null)" != "$TAKO_REPLACE" ]; then
      sign_pid=$(tmux list-panes -t "=$s" -F '#{pane_pid}' 2>/dev/null | head -n 1)
      tmux kill-session -t "=$s" 2>/dev/null
      i=0
      while [ -n "$sign_pid" ] && [ $i -lt 40 ] && kill -0 "$sign_pid" 2>/dev/null; do sleep 0.25; i=$((i + 1)); done
      printf '%s' "$TAKO_REPLACE" > "$shm/tako-$s.replaced"
    fi
    """#

    /// A newer token for the agents already on a box. Says "sent", or "unused" when none is left.
    static let renewScript = """
    #!/bin/sh
    \(prelude)
    \(write)
    \(#"""
    [ -d "$sign_dir/$TAKO_SIGNIN.used" ] || { echo unused; exit 0; }
    # Sessions that ended without a word (tmux itself went) hold nothing back.
    for used in "$sign_dir/$TAKO_SIGNIN.used"/*; do
      tmux has-session -t "=${used##*/}" 2>/dev/null || sign_release "${used##*/}"
    done
    [ -d "$sign_dir/$TAKO_SIGNIN.used" ] || { echo unused; exit 0; }
    sign_lock && sign_write || { echo "can't keep the sign-in in the box's memory" >&2; exit 1; }
    echo sent
    """#)
    """

    /// The user stopped sharing the account.
    static let forgetScript = """
    #!/bin/sh
    \(prelude)
    sign_lock
    rm -f "$sign_dir/$TAKO_SIGNIN.json" || exit 1
    echo forgotten
    """

    /// Only managed credentials, never the user's repo, settings or conversations. Keep the
    /// Codex memory links and usage markers so reattaching agents can receive a fresh token.
    /// A timeout or an unexpected storage layout must not be reported as a verified cleanup.
    static let clearScript = #"""
    #!/bin/sh
    failed=0
    # agy can store its profile in the OS keyring. Never erase a whole shared keyring.
    unset HT_SESSION_ID HT_HOOK_TOKEN CLAUDE_CONFIG_DIR CODEX_HOME
    if command -v agy >/dev/null 2>&1; then
      agy_status() { timeout 2 agy login --status </dev/null >/dev/null 2>&1; }
      status=0; agy_status || status=$?
      case "$status" in
        0) timeout 3 agy logout </dev/null >/dev/null 2>&1 || failed=1
           status=0; agy_status || status=$?
           [ "$status" -eq 1 ] || failed=1 ;;
        1) ;;
        *) failed=1 ;;
      esac
    elif [ -d "$HOME/.gemini/antigravity-cli" ]; then
      failed=1
    fi
    python3 -I - <<'PY' || failed=1
    import fnmatch, os, stat, sys
    # Anchor each operation in the directory we checked. A symlink must never
    # redirect cleanup into another account or the project.
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    errors = []
    def visit(fd, path, verify, recursive=False):
        name, _, rest = path.partition("/")
        names = fnmatch.filter(os.listdir(fd), name) if "*" in name else [name]
        for entry in names:
            try:
                info = os.stat(entry, dir_fd=fd, follow_symlinks=False)
                if rest:
                    child = os.open(entry, flags, dir_fd=fd)
                    try:
                        visit(child, rest, verify, recursive)
                    finally:
                        os.close(child)
                elif entry == "auth.json" and stat.S_ISLNK(info.st_mode):
                    # Only preserve a direct link to a removed token in memory.
                    target = os.readlink(entry, dir_fd=fd)
                    if os.path.dirname(target) == shm + "/tako-signin" and target.endswith(".json"):
                        continue
                    if verify:
                        errors.append(True)
                    else:
                        os.unlink(entry, dir_fd=fd)
                elif verify:
                    errors.append(True)
                elif recursive and stat.S_ISDIR(info.st_mode):
                    child = os.open(entry, flags, dir_fd=fd)
                    try:
                        visit(child, "*", False, True)
                    finally:
                        os.close(child)
                    os.rmdir(entry, dir_fd=fd)
                else:
                    os.unlink(entry, dir_fd=fd)
            except FileNotFoundError:
                pass
            except OSError:
                errors.append(True)
    shm = os.environ.get("TAKO_SHM_DIR") or "/dev/shm"
    targets = (".claude/.credentials.json", ".codex/auth.json", ".tako/accounts/codex/*/auth.json",
               ".tako/accounts/claude-box/*/.credentials.json",
               ".tako/accounts/codex-box/*/auth.json",
               ".gemini/antigravity-cli/token.json", ".gemini/antigravity-cli/auth.json")
    temporary = ("tako-signin/*.json", "tako-signin/.codex-*", "tako-*.env")
    for base, paths, recursive in [(os.environ["HOME"], targets, False),
                                   (shm, temporary, False),
                                   (shm, ("tako-env-tako-*", "tako-carry/tako-*/env"), True)]:
        try:
            root = os.open(base, flags)
            try:
                for verify in (False, True):
                    for path in paths:
                        visit(root, path, verify, recursive)
            finally:
                os.close(root)
        except OSError:
            errors.append(True)
    sys.exit(bool(errors))
    PY
    [ "$failed" = 0 ] || exit 1
    echo tako-credentials-cleared
    """#

    static let releaseFiles = prelude + #"""

    release_files() {
      shm="${TAKO_SHM_DIR:-/dev/shm}"
      rm -rf "$shm/tako-carry/$1" "$shm/tako-env-$1" "$shm/tako-$1.env" || return 1
      if [ -d "$sign_dir" ]; then sign_release "$1" || return 1; fi
    }

    """#

    /// For a pane the user closed: its launcher may not have got to it.
    static func release(_ tmuxSession: String) -> String {
        releaseFiles + "release_files " + shellQuote(tmuxSession)
    }

    /// Before a box is kept as the one others are made from: nothing of any sign-in may be on it.
    static let scrubScript = #"""
    rm -rf "${TAKO_SHM_DIR:-/dev/shm}/tako-signin" "$HOME/.tako/accounts"
    for kept in .codex/auth.json .claude/.credentials.json .local/share/keyrings; do
      [ -e "$HOME/$kept" ] && { echo "a sign-in is on this box: ~/$kept" >&2; exit 1; }
    done
    true
    """#

    /// What Tako looks for on the pane's screen (BoxLogin).
    static let loginMarker = "[tako] Sign in on this box"

    /// The agent's command with what comes before and after it: a sign-in on the box where there
    /// is none, and its use of a sent one ended with it.
    static func launch(_ command: String, session: String, kind: SessionKind?) -> String {
        guard kind?.isAgent == true else { return command }
        return """
        agent() {
        \(command)
        }
        \(prelude)
        sign_in() {
          echo; echo "\(loginMarker)"; echo "Tako clears this sign-in before stopping the box. You may need to sign in after a restart."; echo
          "$@" || echo "[tako] That didn't sign you in."
        }
        # What the user's CLAUDE.md names came to the box after this account's folder was made.
        for item in ${CLAUDE_CONFIG_DIR:+"$HOME/.claude"/*.md}; do
          [ ! -e "$item" ] || [ -e "$CLAUDE_CONFIG_DIR/${item##*/}" ] || ln -s "$item" "$CLAUDE_CONFIG_DIR/${item##*/}"
        done
        # One sign-in per account and box: agents that start together wait for the first one's.
        if [ -n "${TAKO_LOGIN:-}" ]; then
          sign_home="${CLAUDE_CONFIG_DIR:-${CODEX_HOME:-default}}"
          ( umask 077; mkdir -p "$sign_dir" )
          exec 8>"$sign_dir/login-${TAKO_LOGIN%-again}-${sign_home##*/}"
          flock -n 8 || { echo "[tako] Waiting: another agent on this box is signing in to the same account."; flock 8; }
        fi
        # Exit 1 is "not signed in"; anything else is no answer to that question.
        case "${TAKO_LOGIN:-}" in
          claude-again) sign_in "$HOME/.tako/bin/claude" auth login --claudeai ;;
          claude) "$HOME/.tako/bin/claude" auth status >/dev/null 2>&1; [ $? -eq 1 ] && sign_in "$HOME/.tako/bin/claude" auth login --claudeai ;;
          codex-again) sign_in "$HOME/.tako/bin/codex" login --device-auth ;;
          codex) "$HOME/.tako/bin/codex" login status >/dev/null 2>&1; [ $? -eq 1 ] && sign_in "$HOME/.tako/bin/codex" login --device-auth ;;
          agy-again) sign_in env -u HT_SESSION_ID "$HOME/.tako/bin/agy" login --no-browser ;;
          agy) env -u HT_SESSION_ID "$HOME/.tako/bin/agy" login --status >/dev/null 2>&1; [ $? -eq 1 ] && sign_in env -u HT_SESSION_ID "$HOME/.tako/bin/agy" login --no-browser ;;
        esac
        exec 8>&-
        [ -n "${TAKO_SIGNIN:-}" ] || agent
        trap 'sign_release \(session); exit 129' HUP TERM
        trap : INT
        ( agent )
        code=$?
        sign_release \(session)
        exit $code
        """
    }
}

/// A secret that can't end up in a log, a description or a dump by accident.
struct Secret: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String
    init(_ value: String) { self.value = value }
    var description: String { "•••" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}
