import Foundation

/// The box's side of a move. Each script runs under /bin/sh as the box's user, takes what it needs
/// as variables, and answers in lines of "<word> <values>" that this Mac compares with its own.
/// The commits and changes going to a box are put in place by BoxCarry, as for a new agent.
enum MoveScripts {
    /// The folder the agent's account has its sign-in and history in (`BoxSignIn.claudeHome`). The
    /// conversations in it are the box's own, whatever the account.
    private static let claude = #"claude="$HOME/${TAKO_CLAUDE_HOME:-.claude}"; [ -d "$claude" ] || claude="$HOME/.claude""#

    /// What a move can't take, asked in the agent's checkout on either machine by this same script:
    /// a move takes all of the work or says by name why not. `scratch` is a folder it may write to.
    static let refusals = #"""
    records() { tr '\n\0' '?\n'; }
    common=$(git rev-parse --path-format=absolute --git-common-dir)
    is_own_worktree() { [ "$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = "$common" ]; }
    # A box is given up one day, so a submodule's other branches and its stash count too. This Mac keeps
    # its own. The pattern stands for the stash: --glob adds "/*" to a name without one.
    beside=${TAKO_SESSION:+--branches --glob=refs/stas[h]}
    # The first submodule in $1, at any depth, with commits that only this machine has. What the
    # project on GitHub points at counts as pushed, also where no branch leads to it any more.
    unpushed() (
      cd "$1" || exit 0
      base=$(git rev-list --boundary HEAD --not --remotes=origin 2>/dev/null | sed -n 's/^-//p' | head -n 1)
      git ls-files -s -z | records | sed -n 's/^160000 [0-9a-f]* [0-9]	//p' | while IFS= read -r sub; do
        [ -e "$sub/.git" ] || continue
        known=$(git rev-parse -q --verify "${base:-HEAD}:$sub" 2>/dev/null)
        [ -n "$known" ] && git -C "$sub" cat-file -e "$known" 2>/dev/null || known=
        [ -z "$(git -C "$sub" rev-list -n 1 HEAD $beside --not --remotes $known 2>&1)" ] || { echo "$2$sub"; exit; }
        unpushed "$sub" "$2$sub/"
      done | head -n 1
    )
    changes() { git -c core.fsmonitor=false status --porcelain=v1 -z --untracked-files=all --no-renames --ignore-submodules=none > "$scratch/status" 2> "$1"; }
    # The same without the filters git is set up to run. One that isn't installed, or that an app
    # opened from the Finder has no path to, stops git before it says which file it was about.
    changes_unfiltered() (
      n=${GIT_CONFIG_COUNT:-0}
      git config --name-only -z --get-regexp '^filter\..*\.(clean|process|required)$' | records > "$scratch/filters"
      while IFS= read -r key; do
        case "$key" in *.required) value=false ;; *) value= ;; esac
        export "GIT_CONFIG_KEY_$n=$key" "GIT_CONFIG_VALUE_$n=$value"
        n=$((n + 1))
      done < "$scratch/filters"
      export GIT_CONFIG_COUNT=$n
      changes /dev/null
    )
    refuse() {
      export LC_ALL=C
      unread= why=
      changes "$scratch/said" || {
        unread=$(tail -n 3 "$scratch/said" | tr '\n' ' ' | sed 's/ $//')
        why=" (git couldn't run that filter from here: $unread)"
        changes_unfiltered || fail "git couldn't read the agent's folder: $unread"
      }
      records < "$scratch/status" > "$scratch/changes"
      while IFS= read -r line; do
        path=${line#???}
        case "$line" in
          *"/") is_own_worktree "$path" || fail "the folder $path is a repository of its own, which Tako can't move yet. Push it and take it out of the project first" ;;
          [!D][!D]*) [ -d "$path" ] && [ ! -L "$path" ] && fail "submodule $path has changes, which Tako can't move yet. Commit and push it first" ;;
        esac
      done < "$scratch/changes"
      path=$(unpushed . "")
      [ -z "$path" ] || fail "submodule $path has commits or stashes that aren't pushed, which Tako can't move yet. Push it first"
      # In git such a file is only a pointer; what it leads to would stay behind.
      { sed 's/^...//' "$scratch/changes"; git log --format= --name-only --no-renames -c -z HEAD --not --remotes=origin | records; } | sed '/^$/d' | tr '\n' '\0' \
        | git check-attr -z --stdin filter | records | awk 'NR % 3 == 1 { path = $0 } NR % 3 == 0 && $0 != "" && $0 != "unspecified" && $0 != "unset" { print path; exit }' > "$scratch/filtered"
      IFS= read -r path < "$scratch/filtered" && fail "the file $path goes through a git filter such as LFS, which Tako can't move yet. Commit and push it first$why"
      # No file to name, and what git couldn't read isn't known to be all there is.
      [ -z "$unread" ] || fail "git couldn't read the agent's folder: $unread"
      unset LC_ALL
    }

    """#

    /// Shared: where things are, and the id git gives the folder as it is on the disk right now.
    /// That id is worked out in an index and an object folder of its own, so the agent's stay as
    /// they are.
    private static let common = #"""
    #!/bin/sh
    fail() { echo "$*" >&2; exit 1; }
    umask 077
    export GIT_TERMINAL_PROMPT=0 GIT_LITERAL_PATHSPECS=1
    top="$HOME/work/$TAKO_REPO_NAME${TAKO_WT_PATH:+/$TAKO_WT_PATH}"
    move="$HOME/.tako/moves/$TAKO_SESSION"
    cd "$top" 2>/dev/null || fail "the agent's folder isn't on the box"
    [ "$(git rev-parse --show-toplevel)" = "$(pwd -P)" ] || fail "the agent's folder on the box isn't a checkout of its own"
    sum() { sha256sum < "$1" | cut -c1-64; }
    \#(claude)
    scratch=$(mktemp -d) || fail "the box has no room for a temporary folder"
    trap 'rm -rf "$scratch"' EXIT
    mkdir "$scratch/objects"
    \#(refusals)
    objects=$(git rev-parse --path-format=absolute --git-path objects)
    aside() { GIT_INDEX_FILE="$scratch/index" GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" git -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
    look() {
      commit=$(git rev-parse -q --verify 'HEAD^{commit}') || fail "the agent's folder on the box has no commit"
      aside read-tree "$commit" && aside add -A . 2>/dev/null || fail "git on the box couldn't read the agent's folder"
      # What is staged counts although git ignores it, as it is on the disk now.
      git diff-index --cached --name-only --no-renames -z "$commit" > "$scratch/staged" && aside update-index --add --remove --replace -z --stdin < "$scratch/staged" \
        || fail "git on the box couldn't read what is staged"
      # A worktree of the same project in here, such as a helper's, is no part of this agent.
      aside diff-index --cached --no-renames -z --diff-filter=A "$commit" | records | awk 'NR % 2 { new = /^:[0-7]* 160000/ } NR % 2 == 0 && new' > "$scratch/links"
      while IFS= read -r path; do is_own_worktree "$path" && aside update-index --force-remove -- "$path"; done < "$scratch/links"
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
    [ "$(sum "$move/parcel")" = "$TAKO_SUM" ] || fail "the conversation arrived incomplete"
    mkdir "$scratch/x" && tar -xzf "$move/parcel" -C "$scratch/x" || fail "the conversation couldn't be unpacked"
    if [ -s "$scratch/x/staged" ]; then
      git apply --cached --binary --whitespace=nowarn "$scratch/x/staged" 2>/dev/null || fail "what was staged didn't apply on the box"
    fi
    # For `takeBack`: what is staged may be nowhere else.
    git write-tree > "$(git rev-parse --git-path tako-staged)" || fail "the box has no room for the agent"
    echo "staged $(git write-tree)"
    look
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
    # Files git ignores that are older came from this Mac too (its env files); see `takeBack`.
    touch "$(git rev-parse --git-path tako-arrived)" || fail "the box has no room for the agent"
    """#

    /// The box's clone keeps one list of branches and one of stashes for all its agents. Those with
    /// commits GitHub lacks come along under `$refs`, one line each: "branch <number> <id> <name>",
    /// "stash <number> <id> <message>". What belongs to a branch that another folder there has checked
    /// out is another agent's, and only named: "stays <name>".
    private static let others = #"""
    refs="refs/tako/move/$TAKO_SESSION"
    drop() { git for-each-ref --format='%(refname)' "$refs" | while IFS= read -r ref; do git update-ref -d "$ref"; done; }
    others() {
      drop
      own=$(git symbolic-ref -q HEAD)
      git worktree list --porcelain | sed -n 's/^branch //p' | grep -vxF "${own:-none}" > "$scratch/elsewhere"
      git for-each-ref --format='%(objectname) %(refname)' refs/heads > "$scratch/branches"
      git stash list --format='%H %gs' > "$scratch/stashes" 2>/dev/null
      number=0
      bring() { # the kind, the id, its name
        number=$((number + 1))
        [ "$number" -le 100 ] || fail "the box has more than 100 stashes and branches with commits that aren't pushed. Push or delete some there first"
        git update-ref "$refs/$number" "$2" || fail "git on the box couldn't pack $1 $3"
        echo "$1 $number $2 $3"
      }
      while read -r id ref; do
        [ "$ref" = "$own" ] && continue
        [ -n "$(git rev-list -n 1 "$id" --not --remotes=origin)" ] || continue
        if grep -qxF "$ref" "$scratch/elsewhere"; then echo "stays ${ref#refs/heads/}"; else bring branch "$id" "${ref#refs/heads/}"; fi
      done < "$scratch/branches"
      while read -r id said; do
        on=${said#*[Oo]n }
        if grep -qxF "refs/heads/${on%%:*}" "$scratch/elsewhere"; then echo "stays stash \"$said\""; else bring stash "$id" "$said"; fi
      done < "$scratch/stashes"
    }

    """#

    /// Packs the agent's folder and conversation for the way back into `$move/parcel`.
    static let pack = common + others + #"""
    trap 'drop; rm -rf "$scratch"' EXIT
    for unfinished in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD REVERT_HEAD; do
      [ -e "$(git rev-parse --git-path "$unfinished")" ] && fail "a merge or rebase is in progress on the box"
    done
    refuse
    look
    rm -rf "$move" && mkdir -p "$move/x/talk" || fail "the box has no room to pack the agent"
    changes() { aside diff-tree -r -p --binary --full-index --no-renames --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "$1" "$2"; }
    index=$(git write-tree) || fail "git on the box couldn't read what is staged"
    changes "$commit" "$tree" > "$move/x/changes" && changes "$commit" "$index" > "$move/x/staged" || fail "git on the box couldn't pack the changes"
    echo "staged $index"
    others
    if [ -n "$(git rev-list -n 1 HEAD --glob="$refs" --not --remotes=origin)" ]; then
      # Without commits of its own HEAD isn't in it, and git says so.
      git bundle create --quiet "$move/x/commits" HEAD --glob="$refs" --not --remotes=origin 2>/dev/null || fail "git on the box couldn't pack the commits"
      git rev-list --boundary HEAD --glob="$refs" --not --remotes=origin | sed -n 's/^-//p' > "$move/x/needs"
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
    unpacked=$(find "$move/x" -type f -exec cat {} + | wc -c)
    entries=$(find "$move/x" | wc -l)
    tar -czf "$move/parcel" -C "$move/x" . && rm -rf "$move/x" || fail "the box has no room to pack the agent"
    echo "parcel $(sum "$move/parcel")"
    echo "size $(($(wc -c < "$move/parcel"))) $((unpacked)) $((entries)) $(aside ls-tree -r -l "$tree" | awk '{ n += $4 } END { printf "%.0f", n }')"
    git status --porcelain --ignored | sed -n 's/^!! //p' > "$scratch/ignored"
    head -n 40 "$scratch/ignored" | sed 's/^/ignored /'
    echo "count-ignored $(($(wc -l < "$scratch/ignored")))"
    """#

    private static let remove = #"""
    \#(claude)
    if [ -z "${TAKO_LIVES:-}" ]; then
      tmux kill-session -t "=$TAKO_SESSION" 2>/dev/null
      rm -rf "$HOME/.tako/moves/$TAKO_SESSION" "$HOME/.tako/sessions/$TAKO_SESSION.sh" "${TAKO_SHM_DIR:-/dev/shm}/tako-carry/$TAKO_SESSION"
    fi
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || exit 0
    place="$claude/projects/$(printf '%s' "$(pwd -P)/$TAKO_WT_PATH" | sed 's/[^a-zA-Z0-9]/-/g' | cut -c1-200)"
    [ -d "$TAKO_WT_PATH" ] && [ "$(git -C "$TAKO_WT_PATH" symbolic-ref -q --short HEAD)" = "$TAKO_WT_BRANCH" ] || exit 0
    rm -rf "$place/$TAKO_TALK.jsonl" "$place/$TAKO_TALK"
    git worktree remove --force "$TAKO_WT_PATH" 2>/dev/null
    git branch -D "$TAKO_WT_BRANCH" >/dev/null 2>&1

    """#

    /// Takes back what a move that failed or was cut off put on the box: the folder and branch it had made
    /// there, and the copy of the conversation. Right away or days later, only when nothing is there but
    /// what this Mac sent or GitHub has: the copy may have run for a moment. Says "gone" once nothing of it is left, and "differs" when it stays for that.
    /// With `TAKO_LIVES` the agent itself is on the box by now, elsewhere.
    static let takeBack = #"""
    #!/bin/sh
    # A setup that never answered may still be at work.
    exec 8>"${TAKO_SHM_DIR:-/dev/shm}/tako-$TAKO_SESSION.lock"
    flock -w 60 8 || exit 1
    differs() { echo differs; exit 0; }
    [ -n "${TAKO_LIVES:-}" ] || tmux kill-session -t "=$TAKO_SESSION" 2>/dev/null
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || { echo gone; exit 0; }
    if [ ! -e "$TAKO_WT_PATH" ]; then
      git show-ref -q --verify "refs/heads/$TAKO_WT_BRANCH" && differs
      echo gone
      exit 0
    fi

    """# + common + #"""
    [ "$(git symbolic-ref -q --short HEAD)" = "$TAKO_WT_BRANCH" ] || differs
    talk="$claude/projects/$(pwd -P | sed 's/[^a-zA-Z0-9]/-/g' | cut -c1-200)/$TAKO_TALK.jsonl"
    [ ! -e "$talk" ] || [ "$(sum "$talk")" = "$TAKO_TALK_SUM" ] || differs
    # `look` takes no notice of a worktree in here, such as a helper's. The move brought none.
    here=$(pwd -P)
    git worktree list --porcelain | sed -n 's/^worktree //p' > "$scratch/worktrees"
    while IFS= read -r path; do case "$path" in "$here"/*) [ ! -e "$path" ] || differs ;; esac; done < "$scratch/worktrees"
    # Contents can be staged and nowhere on the disk.
    staged=$(cat "$(git rev-parse --git-path tako-staged)" 2>/dev/null) || staged=$(git rev-parse 'HEAD^{tree}')
    [ -n "$staged" ] && [ "$(git write-tree 2>/dev/null)" = "$staged" ] || differs
    look > "$scratch/now"
    if [ "$(cat "$scratch/now")" != "at $TAKO_AT" ]; then
      # Cut off before all of it had arrived. `status` says nothing of files git is told not to look at.
      git ls-files -v -z | records | LC_ALL=C grep -q '^[a-zS] ' && differs
      changes "$scratch/said" && [ ! -s "$scratch/status" ] || differs
      [ "$commit" = "${TAKO_AT% *}" ] || [ -z "$(git rev-list -n 1 HEAD --not --remotes=origin 2>&1)" ] || differs
    fi
    # Without the mark nothing was ever started here.
    mark=$(git rev-parse --path-format=absolute --git-path tako-arrived)
    if [ -e "$mark" ]; then
      git ls-files -z --others --ignored --exclude-standard --directory | xargs -0 -I '{}' find './{}' -cnewer "$mark" -print > "$scratch/since" 2>/dev/null || differs
      [ ! -s "$scratch/since" ] || differs
    fi

    """# + remove + #"""
    [ -e "$TAKO_WT_PATH" ] || git show-ref -q --verify "refs/heads/$TAKO_WT_BRANCH" || echo gone
    """#

    /// Takes what a move packed off the box again. The agent there, if any, isn't touched.
    static let clear = #"""
    #!/bin/sh
    rm -rf "$HOME/.tako/moves/$TAKO_SESSION"
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || exit 0
    git for-each-ref --format='%(refname)' "refs/tako/move/$TAKO_SESSION" | while IFS= read -r ref; do git update-ref -d "$ref"; done
    """#

    /// Whether the agent's account is signed in on the box: "signed 0", or 1 when it isn't, as
    /// `BoxSignIn.launch` reads it.
    static let signedIn = #"""
    #!/bin/sh
    if [ -n "${TAKO_CLAUDE_HOME:-}" ]; then CLAUDE_CONFIG_DIR="$HOME/$TAKO_CLAUDE_HOME"; export CLAUDE_CONFIG_DIR; fi
    "$HOME/.tako/bin/claude" auth status >/dev/null 2>&1 </dev/null
    echo "signed $?"
    """#

    static func environment(_ plan: CloudSessionPlan, _ signIn: BoxSignIn?, talk: String, sum: String? = nil) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_SESSION": plan.tmuxSession, "TAKO_TALK": talk]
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
    func run(_ command: String, input: Data? = nil, limit: Int = 1_000_000, timeout: TimeInterval = 600) throws -> Data {
        var said = "there is no address to reach it at"
        for alias in aliases {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: ssh)
            task.arguments = ["-F", configPath, "-T", "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "ControlPath=\(socketPath)", alias, command]
            let result = try ChildProcess.run(task, input: input, capturesErrors: true, timeout: timeout, limit: limit)
            if result.succeeded { return result.output }
            if result.wroteTooMuch { throw MoveFailure("the box sent more than it said") }
            said = result.timedOut ? "it took too long" : String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // 255 is ssh's own failure: the other address may work.
            guard result.exitCode == 255 else { break }
        }
        throw MoveFailure("the box couldn't be reached over ssh: \(BoxText.printable(String(said.suffix(200))))")
    }

    /// `session`: the agent's tmux session, which names the folder of its move on the box.
    func put(_ data: Data, session: String) throws {
        let folder = "\"$HOME/.tako/moves/\(session)\""
        _ = try run("umask 077; mkdir -p \(folder) && cat > \(folder)/parcel", input: data)
    }

    /// `size`: what the box says it is.
    func get(session: String, size: Int) throws -> Data { try run("cat \"$HOME/.tako/moves/\(session)/parcel\"", limit: size) }
}

extension BoxShell {
    init(endpoint: BoxEndpoint, configPath: String) {
        self.init(configPath: configPath, socketPath: ControlLink.socketPath(boxID: endpoint.boxID),
                  aliases: [endpoint.ipv6 != nil ? endpoint.hostKeyAlias : nil, endpoint.host4 != nil ? endpoint.hostKeyAlias + "-4" : nil].compactMap { $0 })
    }
}
