import CryptoKit
import Foundation

/// The prepared ("golden") box: a stopped box with everything that is the same for every project
/// on it, which new boxes are copied from. Nobody waits for it: the start that finds it missing
/// makes its own box from scratch, and `BoxManager.prepareBase` makes this one after that, in the
/// background, if the question before that start named it and its cost (`offer`). What it costs
/// counts towards today's limit like any other box, and the Boxes list shows it.
///
/// Nothing on it belongs to anyone: no sign-in, token, ssh key, project or conversation. `check`
/// looks for those before it is stopped, and a box that fails is never copied.
///
/// The agent CLIs aren't installed here: boat puts current ones on every machine it hands out,
/// and copies of Tako's own would hide those and go stale.
enum GoldenBox {
    static let project = CloudProject(root: "tako-golden-box", name: "base")
    /// boat keeps a stopped box's disk 14 days; coming back to it starts them again.
    static let refreshAfter: TimeInterval = 12 * 86_400
    /// How long a box that failed the check, or couldn't be copied, is left alone.
    static let unfitFor: TimeInterval = 7 * 86_400
    /// Minutes, not hours, if Tako dies in the middle.
    static let ttlSeconds = 900
    /// In the Boxes list.
    static let title = "Base box for new boxes"
    /// For the question that allows it: about two minutes of a default box.
    static let offer = "With it Tako prepares a base box once, in the background, so that later boxes start faster: about $0.001. Nothing of yours is on it."

    /// The one switch for all of this: off, every box is made from scratch and nothing is prepared.
    /// `defaults write` with `cloudPreparedBox -bool NO` turns it off.
    static var isOn: Bool { UserDefaults.standard.object(forKey: "cloudPreparedBox") as? Bool ?? true }

    /// What Tako remembers of it, in its `BoxRecord`.
    struct State: Codable, Equatable {
        /// `tools` as they were when it was made.
        var tools: String
        /// Why it isn't copied, and since when.
        var unfit: String?
        var since: Date?
    }

    /// Changes when what is installed does, which makes the box anew on the next new project.
    static var tools: String {
        SHA256.hash(data: Data((install(files: []) + scrub + check).utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    enum Use: Equatable { case copy, prepare, skip }

    /// What to do about the prepared box, by all of Tako's records. One is worth making once there
    /// is another box, of whichever project.
    static func use(_ records: [String: BoxRecord], now: Date) -> Use {
        guard isOn else { return .skip }
        guard let record = records[project.key], let state = record.golden else { return records.contains { $0.key != project.key } ? .prepare : .skip }
        if state.tools == tools {
            if state.unfit != nil { return now.timeIntervalSince(state.since ?? .distantPast) < unfitFor ? .skip : .prepare }
            if record.expired != true, let stopped = record.stoppedAt, now.timeIntervalSince(stopped) < refreshAfter { return .copy }
        }
        return .prepare
    }

    /// `files` are Tako's wrappers and settings (RemoteAgentConfig), which carry no token.
    static func install(files: [RemoteAgentConfig.File]) -> String {
        """
        #!/bin/sh
        \(BoxBootstrap.prelude)
        \(BoxBootstrap.install(files))
        command -v tmux >/dev/null 2>&1 || fail "the box has no tmux"
        \(BoxBootstrap.oncePerBox)
        command -v mosh-server >/dev/null 2>&1 || { \(BoxBootstrap.moshInstall); } >/dev/null 2>&1
        command -v mosh-server >/dev/null 2>&1 || fail "mosh couldn't be installed"
        \(BoxBootstrap.firewall)
        echo prepared
        """
    }

    // MARK: - Nothing of the user's

    /// Conversations, by where the CLIs keep them.
    static let conversations = [
        ".claude/projects", ".claude/todos", ".claude/file-history", ".claude/shell-snapshots", ".claude/history.jsonl",
        ".codex/sessions", ".codex/archived_sessions", ".codex/history.jsonl", ".gemini/tmp", ".gemini/antigravity-cli",
    ]

    /// Runs before `check`. No agent ever starts on this box and nothing is carried to it, so there
    /// should be nothing to remove; a change elsewhere that puts something here must not spread.
    static let scrub = """
    #!/bin/sh
    shm="${TAKO_SHM_DIR:-/dev/shm}"
    # The user's agent setup, by the list of what was sent.
    if [ -f "$HOME/.tako/carry/setup/index" ]; then
      cut -d' ' -f3- "$HOME/.tako/carry/setup/index" | while IFS= read -r path; do
        case "/$path/" in *"/../"*) ;; *) rm -f "$HOME/$path" ;; esac
      done
    fi
    # Clones with their env files, launchers, hook tokens, and what was on its way.
    rm -rf "$HOME/work" "$HOME/.tako/sessions" "$HOME/.tako/carry" "$shm/tako-carry" "$shm"/tako-*.env
    for kept in \(conversations.joined(separator: " ")) .bash_history .zsh_history; do rm -rf "$HOME/$kept"; done
    \(BoxSignIn.scrubScript)
    """

    /// Sign-ins and keys by where their tools keep them.
    static let signIns = [
        ".claude/.credentials.json", ".codex/auth.json", ".gemini/oauth_creds.json", ".gemini/google_accounts.json", ".config/gh/hosts.yml",
        ".netrc", ".git-credentials", ".config/git/credentials", ".aws/credentials", ".config/gcloud/credentials.db", ".kube/config",
        ".docker/config.json", ".ssh/id_rsa", ".ssh/id_ecdsa", ".ssh/id_ed25519",
    ]
    static let secretNames = BoxBootstrap.secretNames + [
        "HT_HOOK_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY", "GITHUB_TOKEN", "GEMINI_API_KEY", "GOOGLE_API_KEY",
        "AWS_SECRET_ACCESS_KEY", "NPM_TOKEN",
    ]
    /// What tokens look like, wherever they were left.
    static let patterns = [
        "sk-ant-[A-Za-z0-9_-]{20}", "sk-proj-[A-Za-z0-9_-]{20}", "gh[pousr]_[A-Za-z0-9]{30}", "github_pat_[A-Za-z0-9_]{30}", "AKIA[0-9A-Z]{16}",
        "BEGIN [A-Z ]*PRIVATE KEY", "_authToken=", "\"(oauthAccount|primaryApiKey)\"",
    ]

    /// Prints "found <path or name>" for whatever must not be there, never its contents, and
    /// "checked" once it has looked everywhere. boat's own `~/.ascii` is on every box it makes and
    /// is left out, as are the language toolchains, whose examples look like keys.
    static let check = """
    #!/bin/sh
    shm="${TAKO_SHM_DIR:-/dev/shm}"
    for f in \(signIns.joined(separator: " ")); do [ -s "$HOME/$f" ] && echo "found ~/$f"; done
    for d in work .tako/sessions .tako/carry .tako/accounts \(conversations.joined(separator: " ")); do
      [ -z "$(ls -A "$HOME/$d" 2>/dev/null)" ] || echo "found files in ~/$d"
    done
    for f in "$shm"/tako-*.env; do [ -e "$f" ] && echo "found $f"; done
    [ -z "$(ls -A "$shm/tako-signin" 2>/dev/null)" ] || echo "found sign-ins in $shm/tako-signin"
    for name in \(secretNames.joined(separator: " ")); do eval "[ -z \\"\\${$name:-}\\" ]" || echo "found the variable $name"; done
    find "$HOME" -maxdepth 4 \\( -name .ascii -o -name .cache -o -name .nvm -o -name .npm -o -name .cargo -o -name .rustup -o -name .bun \\
      -o -name node_modules -o -path "$HOME/.local/share" -o -path "$HOME/.local/lib" \\) -prune -o -type f -size -1024k -print0 2>/dev/null \\
      | xargs -0 grep -IlE '\(patterns.joined(separator: "|"))' 2>/dev/null | sed "s|^$HOME/|found a secret in ~/|"
    grep -IlE '\(patterns.joined(separator: "|"))' /etc/environment /etc/profile /etc/profile.d/* 2>/dev/null | sed "s|^|found a secret in |"
    echo checked
    """

    /// Nil when the box is clean, else what was found, for the pane.
    static func problem(in result: BoxCommandResult) -> String? {
        let lines = result.stdout.split(separator: "\n").map(String.init)
        let found = lines.filter { $0.hasPrefix("found ") }.map { String($0.dropFirst("found ".count)) }
        if !found.isEmpty { return "it holds " + found.prefix(3).joined(separator: ", ") + (found.count > 3 ? " and more" : "") }
        return result.succeeded && lines.last == "checked" ? nil : "Tako couldn't look through it"
    }
}
