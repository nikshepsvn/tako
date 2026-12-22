import Foundation

/// The box's side of a move. Each script runs under /bin/sh as the box's user, takes what it needs
/// as variables, and answers in lines of "<word> <values>" that this Mac compares with its own.
/// The commits and changes going to a box are put in place by BoxCarry, as for a new agent.
enum MoveScripts {
    /// The folder the agent's account has its sign-in and history in (`BoxSignIn.claudeHome`). The
    /// conversations in it are the box's own, whatever the account.
    private static let claude = #"claude="$HOME/${TAKO_CLAUDE_HOME:-.claude}"; [ -d "$claude" ] || claude="$HOME/.claude""#

    /// Shared: where things are, and the id git gives the folder as it is on the disk right now.
    /// That id is worked out in an index and an object folder of its own, so the agent's stay as
    /// they are.
    private static let common = #"""
    #!/bin/sh
    fail() { echo "$*" >&2; exit 1; }
    umask 077
    export GIT_TERMINAL_PROMPT=0 GIT_LITERAL_PATHSPECS=1
    top="$HOME/work/$TAKO_REPO_NAME${TAKO_WT_PATH:+/$TAKO_WT_PATH}"
    move="$HOME/.tako/moves/$TAKO_MOVE"
    cd "$top" 2>/dev/null || fail "the agent's folder isn't on the box"
    [ "$(git rev-parse --show-toplevel)" = "$(pwd -P)" ] || fail "the agent's folder on the box isn't a checkout of its own"
    sum() { sha256sum < "$1" | cut -c1-64; }
    \#(claude)
    scratch=$(mktemp -d) || fail "the box has no room for a temporary folder"
    trap 'rm -rf "$scratch"' EXIT
    mkdir "$scratch/objects"
    objects=$(git rev-parse --path-format=absolute --git-path objects)
    aside() { GIT_INDEX_FILE="$scratch/index" GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
    look() {
      commit=$(git rev-parse -q --verify 'HEAD^{commit}') || fail "the agent's folder on the box has no commit"
      aside read-tree "$commit" && aside add -A . 2>/dev/null || fail "git on the box couldn't read the agent's folder"
      tree=$(aside write-tree) || fail "git on the box couldn't read the agent's folder"
      echo "at $commit $tree"
    }

    """#

    /// What the box's clone has already, so a move never lands on a name in use.
    static let names = #"""
    #!/bin/sh
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || exit 0
    git for-each-ref --format='%(refname:lstrip=2)' refs/heads
    ls -1 .claude/worktrees .tako/worktrees 2>/dev/null
    exit 0
    """#

    /// Only the folder's ids: nothing may have changed between packing and the switch.
    static let look = common + #"""
    look
    talk=$(ls -t "$claude"/projects/*/"$TAKO_TALK.jsonl" 2>/dev/null | head -n 1)
    echo "talk $(sum "$talk")"
    """#

    /// Proves the folder BoxCarry filled, restores what was staged, and puts the conversation where
    /// Claude looks for it. An earlier copy of it on the box is kept under another name: with two,
    /// Claude finds neither (https://code.claude.com/docs/en/sessions).
    static let receive = common + #"""
    # What the Mac sent counts, whatever this box's own ignore list says of it.
    aside() { GIT_INDEX_FILE="$scratch/index" GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.excludesFile=/dev/null "$@"; }
    look
    [ "$(sum "$move/parcel")" = "$TAKO_SUM" ] || fail "the conversation arrived incomplete"
    mkdir "$scratch/x" && tar -xzf "$move/parcel" -C "$scratch/x" || fail "the conversation couldn't be unpacked"
    if [ -s "$scratch/x/staged" ]; then
      git apply --cached --binary --whitespace=nowarn "$scratch/x/staged" 2>/dev/null || fail "what was staged didn't apply on the box"
    fi
    echo "staged $(git write-tree)"
    id="$TAKO_TALK"
    place="$claude/projects/$(pwd -P | sed 's/[^a-zA-Z0-9]/-/g' | cut -c1-200)"
    mkdir -p "$place" || fail "the box couldn't store the conversation"
    for old in "$claude"/projects/*/"$id.jsonl"; do
      [ -f "$old" ] && { mv "$old" "$old.replaced-$(date +%s)-$$" || fail "an earlier copy of the conversation is in the way"; }
    done
    for part in file-history tasks; do
      if [ -d "$scratch/x/$part" ]; then mkdir -p "$claude/$part" && cp -R "$scratch/x/$part/." "$claude/$part/" || fail "the box couldn't store the conversation"; fi
    done
    if [ -d "$scratch/x/talk/$id" ]; then mkdir -p "$place/$id" && cp -R "$scratch/x/talk/$id/." "$place/$id/" || fail "the box couldn't store the conversation"; fi
    cp "$scratch/x/talk/$id.jsonl" "$place/$id.tako-tmp" && mv -f "$place/$id.tako-tmp" "$place/$id.jsonl" || fail "the box couldn't store the conversation"
    echo "talk $(sum "$place/$id.jsonl")"
    rm -rf "$move"
    """#

    /// Packs the agent's folder and conversation for the way back into `$move/parcel`.
    static let pack = common + #"""
    for unfinished in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD REVERT_HEAD; do
      [ -e "$(git rev-parse --git-path "$unfinished")" ] && fail "a merge or rebase is in progress on the box"
    done
    look
    rm -rf "$move" && mkdir -p "$move/x/talk" || fail "the box has no room to pack the agent"
    changes() { aside diff-tree -r -p --binary --full-index --no-renames --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "$1" "$2"; }
    index=$(git write-tree) || fail "git on the box couldn't read what is staged"
    changes "$commit" "$tree" > "$move/x/changes" && changes "$commit" "$index" > "$move/x/staged" || fail "git on the box couldn't pack the changes"
    echo "staged $index"
    if [ "$(git rev-list --count "$commit" --not --remotes=origin)" != 0 ]; then
      git bundle create --quiet "$move/x/commits" HEAD --not --remotes=origin || fail "git on the box couldn't pack the commits"
      git rev-list --boundary "$commit" --not --remotes=origin | sed -n 's/^-//p' > "$move/x/needs"
    fi
    id="$TAKO_TALK"
    talk=$(ls -t "$claude"/projects/*/"$id.jsonl" 2>/dev/null | head -n 1)
    [ -n "$talk" ] || fail "its conversation isn't on the box"
    cp "$talk" "$move/x/talk/$id.jsonl" || fail "the box has no room to pack the conversation"
    [ -d "${talk%.jsonl}" ] && cp -R "${talk%.jsonl}" "$move/x/talk/$id"
    for part in file-history tasks; do
      [ -d "$claude/$part/$id" ] && mkdir -p "$move/x/$part" && cp -R "$claude/$part/$id" "$move/x/$part/$id"
    done
    echo "talk $(sum "$move/x/talk/$id.jsonl")"
    tar -czf "$move/parcel" -C "$move/x" . && rm -rf "$move/x" || fail "the box has no room to pack the agent"
    echo "parcel $(sum "$move/parcel")"
    git status --porcelain --ignored | sed -n 's/^!! //p' | head -n 40 | sed 's/^/ignored /'
    """#

    /// Takes back what a move that failed put on the box: the folder and branch it had made there,
    /// and the copy of the conversation. Only while that agent never ran a turn.
    static let undo = #"""
    #!/bin/sh
    \#(claude)
    tmux kill-session -t "=$TAKO_SESSION" 2>/dev/null
    rm -rf "$HOME/.tako/moves/$TAKO_MOVE" "$HOME/.tako/sessions/$TAKO_SESSION.sh" "${TAKO_SHM_DIR:-/dev/shm}/tako-carry/$TAKO_SESSION"
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || exit 0
    place="$claude/projects/$(printf '%s' "$(pwd -P)/$TAKO_WT_PATH" | sed 's/[^a-zA-Z0-9]/-/g' | cut -c1-200)"
    [ -d "$TAKO_WT_PATH" ] && [ "$(git -C "$TAKO_WT_PATH" symbolic-ref -q --short HEAD)" = "$TAKO_WT_BRANCH" ] || exit 0
    rm -rf "$place/$TAKO_TALK.jsonl" "$place/$TAKO_TALK"
    git worktree remove --force "$TAKO_WT_PATH" 2>/dev/null
    git branch -D "$TAKO_WT_BRANCH" >/dev/null 2>&1
    exit 0
    """#

    /// Whether the agent's account is signed in on the box: "signed 0", or 1 when it isn't, as
    /// `BoxSignIn.launch` reads it.
    static let signedIn = #"""
    #!/bin/sh
    if [ -n "${TAKO_CLAUDE_HOME:-}" ]; then CLAUDE_CONFIG_DIR="$HOME/$TAKO_CLAUDE_HOME"; export CLAUDE_CONFIG_DIR; fi
    "$HOME/.tako/bin/claude" auth status >/dev/null 2>&1 </dev/null
    echo "signed $?"
    """#

    static func environment(_ plan: CloudSessionPlan, _ signIn: BoxSignIn?, move: String, talk: String, sum: String? = nil) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_SESSION": plan.tmuxSession, "TAKO_MOVE": move, "TAKO_TALK": talk]
        env["TAKO_WT_PATH"] = plan.worktreePath
        env["TAKO_WT_BRANCH"] = plan.worktreeBranch
        env["TAKO_SUM"] = sum
        env["TAKO_CLAUDE_HOME"] = signIn?.claudeHome
        return env
    }

    /// The values after `word` on its line.
    static func answer(_ word: String, in output: String) -> [String]? {
        output.split(separator: "\n").first { $0.hasPrefix(word + " ") }.map { $0.split(separator: " ").dropFirst().map(String.init) }
    }

    static func answers(_ word: String, in output: String) -> [String] {
        output.split(separator: "\n").filter { $0.hasPrefix(word + " ") }.map { String($0.dropFirst(word.count + 1)) }
    }
}

/// One command on a box over ssh, with bytes in and out: for conversations, which are too big for
/// boat's command API and none of its business. It rides on the bridge link's connection when that
/// is up, and dials the pinned host itself when it isn't.
struct BoxShell: Sendable {
    var configPath: String
    var socketPath: String
    var aliases: [String]
    var ssh = ControlLink.sshPath

    /// Blocking; off the main thread.
    func run(_ command: String, input: Data? = nil, timeout: TimeInterval = 600) throws -> Data {
        var said = "there is no address to reach it at"
        for alias in aliases {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: ssh)
            task.arguments = ["-F", configPath, "-T", "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "ControlPath=\(socketPath)", alias, command]
            let result = try ChildProcess.run(task, input: input, capturesErrors: true, timeout: timeout)
            if result.succeeded { return result.output }
            said = result.timedOut ? "it took too long" : String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // 255 is ssh's own failure: the other address may work.
            guard result.exitCode == 255 else { break }
        }
        throw MoveFailure("the box couldn't be reached over ssh: \(BoxText.printable(String(said.suffix(200))))")
    }

    func put(_ data: Data, move: String) throws {
        let folder = "\"$HOME/.tako/moves/\(move)\""
        _ = try run("umask 077; mkdir -p \(folder) && cat > \(folder)/parcel", input: data)
    }

    func get(move: String) throws -> Data { try run("cat \"$HOME/.tako/moves/\(move)/parcel\"") }
}

extension BoxShell {
    init(endpoint: BoxEndpoint, configPath: String) {
        self.init(configPath: configPath, socketPath: ControlLink.socketPath(boxID: endpoint.boxID),
                  aliases: [endpoint.ipv6 != nil ? endpoint.hostKeyAlias : nil, endpoint.host4 != nil ? endpoint.hostKeyAlias + "-4" : nil].compactMap { $0 })
    }
}
