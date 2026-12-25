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
    codex_rollout() {
      name=${TAKO_ROLLOUT:-}
      case "$name" in
        rollout-????-??-??T??-??-??-"$TAKO_TALK".jsonl) ;;
        *) return 1 ;;
      esac
      case "$name" in *[!a-zA-Z0-9.-]*) return 1 ;; esac
      datepart=$(printf '%s' "$name" | cut -c9-18 | tr - /)
      case "$datepart" in *[!0-9/]*) return 1 ;; esac
      rollout="$HOME/.codex/sessions/$datepart/$name"
      receipt=$(git rev-parse --git-path tako-rollout) || return 1
    }
    # A retry may encounter a different file at exactly the same path, even with
    # identical contents. Record ownership before publishing the exclusive link.
    rollout_identity() {
      inode=$(ls -di "$1" 2>/dev/null | awk '{print $1}')
      [ -n "$inode" ] && printf '%s %s\n' "$inode" "$name"
    }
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

    // The agent can exit or change either tree after reporting its session ID.
    static let liveCopy = common + #"""
    look
    staged=$(git write-tree) || fail "the cloud index is unreadable"
    echo "staged $staged"
    tmux has-session -t "=$TAKO_SESSION" 2>/dev/null || fail "the cloud agent exited during startup"
    """#

    /// Codex and agy share a history root across the box's accounts. Never guess a
    /// rollout by mtime. SQLite's backup reads one committed view, including WAL.
    /// Use the same operation to pack, recheck, and identify a previous return.
    private static let snapshot = #"""
    snapshot() {
      python3 -I -S - "$1" "$2" <<'TAKO_HISTORY' || fail "the box couldn't verify the saved conversation"
    import contextlib, hashlib, json, os, pathlib, re, shutil, sqlite3, sys, time, uuid
    action, folder = sys.argv[1], pathlib.Path(sys.argv[2])
    previous = action == 'previous'
    env = os.environ
    kind, ident = env['TAKO_MOVE_KIND'], env['TAKO_TALK']
    home = pathlib.Path.home().resolve()
    if str(uuid.UUID(ident)) != ident.lower():
        sys.exit("invalid conversation id")
    if kind == 'codex':
        base = home / '.codex/sessions'
        candidates = list(base.glob('*/*/*/rollout-*-' + ident + '.jsonl'))
        if len(candidates) != 1:
            sys.exit("Codex needs exactly one rollout for this conversation")
        source = candidates[0]
        name = source.name
        expected = env.get('TAKO_PREVIOUS_ROLLOUT' if previous else 'TAKO_ROLLOUT')
        if (previous or expected) and expected != name:
            sys.exit("the Codex rollout changed")
        if not re.fullmatch(r'rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-' + ident + r'[.]jsonl', name):
            sys.exit("invalid Codex rollout name")
        if source.parent != base / name[8:18].replace('-', '/'):
            sys.exit("invalid Codex rollout date")
        target = folder / 'talk' / (ident + '.jsonl')
    elif kind == 'agy':
        source = home / '.gemini/antigravity-cli/conversations' / (ident + '.db')
        target = folder / 'conversation.db'
    else:
        sys.exit("unsupported agent")
    if source.resolve() != source or not source.is_file():
        sys.exit("the saved conversation is missing or linked")
    def identity():
        info = source.lstat()
        return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
    original = identity()
    if kind == 'codex':
        target.parent.mkdir(exist_ok=True)
        with source.open('rb') as src, target.open('xb') as dst:
            shutil.copyfileobj(src, dst)
        with target.open('rb') as f:
            meta = json.loads(f.readline())
        if meta.get('type') != 'session_meta' or meta.get('payload', {}).get('id') != ident:
            sys.exit("the rollout is for a different Codex thread")
        if not previous:
            print('rollout', name)
    else:
        def has_sidecars():
            found = False
            for suffix in ('-wal', '-shm', '-journal'):
                side = pathlib.Path(str(source) + suffix)
                if side.is_symlink() or (side.exists() and (previous or not side.is_file())):
                    sys.exit("Antigravity's previous conversation may still be in use")
                found |= side.exists()
            return found
        # Avoid creating WAL sidecars merely by reading a closed database. If
        # they exist, include committed frames. Refuse a transition mid-copy.
        active = has_sidecars()
        uri = source.as_uri() + '?mode=ro' + ('' if active else '&immutable=1')
        deadline = time.monotonic() + 30
        def progress(*_):
            if time.monotonic() > deadline:
                sys.exit("Antigravity's conversation is busy")
        with contextlib.closing(sqlite3.connect(uri, uri=True)) as src, contextlib.closing(sqlite3.connect(target)) as dst:
            src.backup(dst, pages=256, progress=progress)
        if active != has_sidecars():
            sys.exit("Antigravity's conversation changed while copying")
    digest = hashlib.sha256()
    with target.open('rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            digest.update(block)
    if identity() != original:
        sys.exit("the saved conversation changed while copying")
    if previous:
        if digest.hexdigest() != env.get('TAKO_PREVIOUS_TALK'):
            sys.exit("the conversation on the box has changed since it came home")
        # Outside the CLI's lookup patterns. Never overwrite a previous backup.
        backup = source.with_name(source.name + '.returned-' + uuid.uuid4().hex)
        os.link(source, backup)
        source.unlink()
    else:
        print('talk', digest.hexdigest())
    TAKO_HISTORY
    }

    """#

    /// Only the folder's ids: nothing may have changed between packing and the switch.
    static let look = common + snapshot + #"""
    look
    index=$(git write-tree) || fail "git on the box couldn't read what is staged"
    echo "staged $index"
    if [ "${TAKO_MOVE_KIND:-claude}" = claude ]; then
      talk=$(ls -t "$claude"/projects/*/"$TAKO_TALK.jsonl" 2>/dev/null | head -n 1)
      echo "talk $(sum "$talk")"
    else
      snapshot check "$scratch"
    fi
    """#

    /// Proves the folder BoxCarry filled, restores what was staged, and puts the conversation where
    /// Claude looks for it. An earlier copy of it on the box is kept under another name: with two,
    /// Claude finds neither (https://code.claude.com/docs/en/sessions).
    static let receive = common + snapshot + #"""
    # What the Mac sent counts, whatever this box's own ignore list says of it.
    aside() { GIT_INDEX_FILE="$scratch/index" GIT_OBJECT_DIRECTORY="$scratch/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.excludesFile=/dev/null "$@"; }
    [ "$(sum "$move/parcel")" = "$TAKO_SUM" ] || fail "the conversation arrived incomplete"
    mkdir "$scratch/x" && tar -xzf "$move/parcel" -C "$scratch/x" || fail "the conversation couldn't be unpacked"
    if [ -s "$scratch/x/staged" ]; then
      git apply --cached --binary --whitespace=nowarn "$scratch/x/staged" 2>/dev/null || fail "what was staged didn't apply on the box"
    fi
    # For `takeBack`: what is staged may be nowhere else.
    git write-tree > "$(git rev-parse --git-path tako-staged)" || fail "the box has no room for the agent"
    \#(MoveDependencies.install)
    echo "staged $(git write-tree)"
    look
    id="$TAKO_TALK"
    dest=""
    case "${TAKO_MOVE_KIND:-claude}" in
      codex)
        # Codex indexes rollout files by date and UUID. Preserve their original basename.
        source="$scratch/x/talk/$id.jsonl"
        codex_rollout || fail "invalid Codex rollout name"
        dest="$rollout"
        ;;
      agy)
        source="$scratch/x/conversation.db"
        dest="$HOME/.gemini/antigravity-cli/conversations/$id.db"
        ;;
      claude)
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
        ;;
      *) fail "unsupported agent" ;;
    esac
    if [ -n "${dest:-}" ]; then
      mkdir -p "${dest%/*}" || fail "couldn't create the history folder"
      if [ -f "$dest" ] && [ -n "${TAKO_PREVIOUS_TALK:-}" ]; then snapshot previous "$scratch"; fi
      [ ! -e "$dest" ] && [ ! -L "$dest" ] || fail "the conversation already exists on the box"
      [ ! -e "$dest-wal" ] && [ ! -e "$dest-shm" ] || fail "a previous conversation is still open on the box"
      # An exclusive link avoids overwriting another session, even during parallel starts.
      tmp=$(mktemp "$dest.tako-XXXXXXXX") || fail "the conversation couldn't be staged on the box"
      cp "$source" "$tmp" || { rm -f "$tmp"; fail "the conversation couldn't be copied on the box"; }
      if [ "${TAKO_MOVE_KIND:-}" = codex ]; then
        rollout_identity "$tmp" > "$receipt" || { rm -f "$tmp"; fail "the box couldn't record the rollout"; }
      fi
      ln "$tmp" "$dest" || { rm -f "$tmp"; fail "the conversation already exists or couldn't be saved on the box"; }
      rm -f "$tmp"
      echo "talk $(sum "$dest")"
    fi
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
    static let pack = common + others + snapshot + #"""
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
    if [ "${TAKO_MOVE_KIND:-claude}" = claude ]; then
      talk=$(ls -t "$claude"/projects/*/"$id.jsonl" 2>/dev/null | head -n 1)
      [ -n "$talk" ] || fail "its conversation isn't on the box"
      cp "$talk" "$move/x/talk/$id.jsonl" || fail "the box has no room to pack the conversation"
      [ -d "${talk%.jsonl}" ] && cp -R "${talk%.jsonl}" "$move/x/talk/$id"
      for part in file-history tasks; do
        [ -d "$claude/$part/$id" ] && mkdir -p "$move/x/$part" && cp -R "$claude/$part/$id" "$move/x/$part/$id"
      done
      echo "talk $(sum "$move/x/talk/$id.jsonl")"
    else
      snapshot pack "$move/x"
    fi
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
    if [ "${TAKO_MOVE_KIND:-claude}" = claude ]; then
      rm -rf "$place/$TAKO_TALK.jsonl" "$place/$TAKO_TALK"
    elif [ "${TAKO_MOVE_KIND:-}" = agy ] && [ -n "${talk:-}" ] && [ -f "$talk" ]; then
      rm -f "$talk"
    fi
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
    \#(BoxSignIn.releaseFiles)
    if [ -z "${TAKO_LIVES:-}" ]; then
      tmux kill-session -t "=$TAKO_SESSION" 2>/dev/null
      release_files "$TAKO_SESSION" || exit 1
    fi
    cd "$HOME/work/$TAKO_REPO_NAME" 2>/dev/null || { echo gone; exit 0; }
    if [ ! -e "$TAKO_WT_PATH" ]; then
      git show-ref -q --verify "refs/heads/$TAKO_WT_BRANCH" && differs
      echo gone
      exit 0
    fi

    """# + common + #"""
    [ "$(git symbolic-ref -q --short HEAD)" = "$TAKO_WT_BRANCH" ] || differs
    case "${TAKO_MOVE_KIND:-claude}" in
      codex)
        # A live agent in another worktree uses this same account-wide history.
        [ -z "${TAKO_LIVES:-}" ] || differs
        codex_rollout || differs
        if [ -e "$rollout" ] || [ -L "$rollout" ]; then
          [ -f "$rollout" ] && [ ! -L "$rollout" ] && [ -f "$receipt" ] || differs
          [ "$(sum "$rollout")" = "$TAKO_TALK_SUM" ] || differs
          identity=$(rollout_identity "$rollout") || differs
          [ "$identity" = "$(cat "$receipt")" ] || differs
          # A changed worktree below must stay, but this unchanged copy should
          # not prevent a retry into a new worktree.
          rm -f "$rollout" || exit 1
        fi
        talk=""
        ;;
      agy) talk="$HOME/.gemini/antigravity-cli/conversations/$TAKO_TALK.db"
           [ ! -e "$talk-wal" ] && [ ! -e "$talk-shm" ] || differs ;;
      *) talk="$claude/projects/$(pwd -P | sed 's/[^a-zA-Z0-9]/-/g' | cut -c1-200)/$TAKO_TALK.jsonl" ;;
    esac
    # Never take a pre-existing conversation when receive refused to overwrite it.
    if [ "${TAKO_MOVE_KIND:-claude}" != claude ] && [ -e "$talk" ]; then
      [ -f "$(git rev-parse --git-path tako-arrived)" ] || differs
    fi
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
      if [ "${TAKO_MOVE_KIND:-}" = codex ] && [ -f "$(git rev-parse --git-path tako-arrived)" ]; then differs; fi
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

    /// Only a fixed diagnostic leaves the box. The pane can contain credentials and project text.
    /// An exact session target ends in a colon for commands expecting a pane.
    static let startupStatus = #"""
    #!/bin/sh
    status() { printf 'startup %s\n' "$1"; exit 0; }
    [ -n "${TAKO_SESSION:-}" ] || status missing
    tmux has-session -t "=$TAKO_SESSION" 2>/dev/null || status missing
    target="=$TAKO_SESSION:"
    pane=$(tmux display-message -p -t "$target" '#{pane_id}' 2>/dev/null) || status paneUnavailable
    [ -n "$pane" ] || status paneUnavailable
    dead=$(tmux display-message -p -t "$pane" '#{pane_dead}' 2>/dev/null) || status paneUnavailable
    screen=$(tmux capture-pane -p -J -t "$pane" 2>/dev/null) || status captureUnavailable
    matches() { printf '%s\n' "$screen" | grep -Eiq -- "$1" 2>/dev/null; }
    matches 'no (previous )?(conversation|session|thread) (found|exists)|could not (find|resume) (the )?(conversation|session|thread)|failed to resume (the )?(conversation|session|thread)|(session|conversation|thread) .*not found' && status resume
    [ "$dead" != 1 ] || status dead
    matches 'quick safety check:|trust this (folder|repository)[?]|do you trust the (files in this folder|contents of this project)[?]|yes, i trust this folder' && status trust
    matches 'loading development channels|i am using this for local development' && status channel
    matches 'sign in on this box|select (a )?login method|sign in (to|with) (claude|chatgpt|codex|google|device code)|not (logged|signed) in|please run /login|authentication (required|failed)|invalid api key|paste code here|enter (the )?authorization code' && status auth
    matches 'choose (the |a )?text style|select (a |your )?theme|choose (a |your )?theme|terminal setup|set up your terminal|press enter to continue|bypass permissions mode' && status onboarding
    matches '(^|[[:space:]])(error|fatal|panic):|command not found|permission denied|no such file or directory|failed to (start|launch|load config)|unknown option|unrecognized (option|argument)' && status error
    # Unknown interactive startup screens must never get keystrokes.
    if matches '^[[:space:]]*(❯|›|>)[[:space:]]+[^[:space:]]' && matches 'enter (to )?(confirm|select|continue)|esc (to )?(quit|cancel)|navigate .*enter'; then
      status interaction
    fi
    # Only count evidence of a hook. Never read its payload or the authentication file.
    case "${TAKO_PROBE_ID:-}" in ""|*[!A-Fa-f0-9-]*) status pending ;; esac
    q="${TAKO_SHM_DIR:-/dev/shm}/tako-hooks/$TAKO_PROBE_ID"
    for f in "$q"/[0-9]*.*; do [ ! -f "$f" ] || status queued; done
    [ ! -s "$q/last" ] || status hookSeen
    status noHook
    """#

    /// The local tab still shows the original agent during startup. A repository prompt
    /// covers more than the worktree, so verify both paths and report that scope explicitly.
    /// After a user confirms, check both the pane and the full screen again before Enter.
    static let folderQuestion = #"""
    [ -n "${TAKO_SESSION:-}" ] && [ -n "${TAKO_REPO_NAME:-}" ] && [ -n "${TAKO_WT_PATH:-}" ] || exit 0
    pane=$(tmux display-message -p -t "=$TAKO_SESSION:" '#{pane_id}' 2>/dev/null) || exit 0
    [ -n "$pane" ] || exit 0
    screen=$(tmux capture-pane -p -J -t "$pane" 2>/dev/null) || exit 0
    folder="$HOME/work/$TAKO_REPO_NAME/$TAKO_WT_PATH"
    has() { printf '%s\n' "$screen" | grep -Fq -- "$1"; }
    repo="$HOME/work/$TAKO_REPO_NAME"
    pid=$(tmux display-message -p -t "$pane" '#{pane_pid}') || exit 0
    case "$pid" in ''|*[!0-9]*) exit 0 ;; esac
    same_worktree() {
      [ "$(tmux display-message -p -t "$pane" '#{pane_pid}')" = "$pid" ] &&
        [ "$(readlink "/proc/$pid/cwd")" = "$folder" ] &&
        [ "$(git -C "$folder" rev-parse --path-format=absolute --git-common-dir)" = "$repo/.git" ]
    }
    same_worktree || exit 0
    scope=folder
    question="Yes, I trust this folder"
    short="~/work/$TAKO_REPO_NAME/$TAKO_WT_PATH"
    target="$folder"
    case "$TAKO_MOVE_KIND" in
      codex) has 'Trust this folder?' || exit 0 ;;
      agy) has 'Do you trust the contents of this project?' || exit 0 ;;
      claude)
        if has 'Trust this repository?'; then
          scope=repository
          question="Yes, I trust this repository"
          target="$repo"
          short="~/work/$TAKO_REPO_NAME"
        else
          has 'Quick safety check:' || has 'Do you trust the files in this folder?' || has 'Trust this folder?' || exit 0
        fi ;;
      *) exit 0 ;;
    esac
    # Exactly one selection and two adjacent choices. Reject another path or ambiguous menu.
    selection() {
      awk -v kind="$TAKO_MOVE_KIND" -v folder="$target" -v short="$short" -v question="$question" '
      {
        sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "")
        if (kind != "codex") sub(/^Accessing workspace:[[:space:]]*/, "")
        if ($0 == folder || $0 == short) paths++
        else if ($0 ~ /^(~)?\//) wrong++
        if (sub(/^(❯|›|>)[[:space:]]*/, "")) { cursor = NR; cursors++ }
        if (kind == "codex") {
          if ($0 ~ /^1[.][[:space:]]+Trust and continue$/) { yes = NR; choices++ }
          if ($0 ~ /^2[.][[:space:]]+Quit$/) { no = NR; choices++ }
        } else {
          if (kind == "claude") sub(/^[12][.)][[:space:]]+/, "")
          if ($0 == question) { yes = NR; choices++ }
          if ($0 == "No, exit") { no = NR; choices++ }
        }
      }
      END {
        if (paths != 1 || wrong || cursors != 1 || choices != 2 || !yes || !no) exit 1
        if (yes != no + 1 && yes != no - 1) exit 1
        if (cursor == yes) print "Enter"
        else if (cursor == no) print (yes > no ? "Down" : "Up")
        else exit 1
      }'
    }
    key=$(printf '%s\n' "$screen" | selection) || exit 0
    fingerprint=$(printf '%s\n%s\n%s\n%s' "$scope" "$pid" "$pane" "$screen" | sha256sum | cut -c1-64)
    [ "${#fingerprint}" = 64 ] || exit 0
    if [ -z "${TAKO_CONFIRM:-}" ]; then echo "trust $fingerprint $scope"; exit 0; fi
    [ "$fingerprint" = "$TAKO_CONFIRM" ] || exit 0
    [ "$(tmux capture-pane -p -J -t "$pane")" = "$screen" ] || exit 0
    if [ "$key" != Enter ]; then
      tmux send-keys -t "$pane" "$key" || exit 1
      # Do not submit until the CLI has actually highlighted its affirmative option.
      sleep 0.3
      selected=$(tmux capture-pane -p -J -t "$pane") || exit 0
      [ "$(printf '%s\n' "$selected" | selection)" = Enter ] || exit 0
      normalize() { sed -E 's/^[[:space:]]*(❯|›|>)?[[:space:]]*//'; }
      [ "$(printf '%s\n' "$selected" | normalize)" = "$(printf '%s\n' "$screen" | normalize)" ] || exit 0
      screen="$selected"
    fi
    same_worktree || exit 0
    [ "$(tmux capture-pane -p -J -t "$pane")" = "$screen" ] || exit 0
    tmux send-keys -t "$pane" Enter || exit 1
    echo "confirmed $scope"
    """#

    /// Whether the agent's account is signed in on the box: "signed 0", or 1 when it isn't, as
    /// `BoxSignIn.launch` reads it.
    static let signedIn = #"""
    #!/bin/sh
    if [ -n "${TAKO_CLAUDE_HOME:-}" ]; then CLAUDE_CONFIG_DIR="$HOME/$TAKO_CLAUDE_HOME"; export CLAUDE_CONFIG_DIR; fi
    case "${TAKO_MOVE_KIND:-claude}" in
      codex)
        if [ -n "${TAKO_CODEX_HOME:-}" ]; then export CODEX_HOME="$HOME/$TAKO_CODEX_HOME"; fi
        "$HOME/.tako/bin/codex" login status ;;
      agy) env -u HT_SESSION_ID "$HOME/.tako/bin/agy" login --status ;;
      claude) "$HOME/.tako/bin/claude" auth status ;;
      *) exit 1 ;;
    esac >/dev/null 2>&1 </dev/null
    echo "signed $?"
    """#

    static func environment(_ plan: CloudSessionPlan, _ signIn: BoxSignIn?, talk: String, sum: String? = nil) -> [String: String] {
        var env = ["TAKO_REPO_NAME": plan.projectName, "TAKO_SESSION": plan.tmuxSession, "TAKO_TALK": talk]
        env["TAKO_WT_PATH"] = plan.worktreePath
        env["TAKO_WT_BRANCH"] = plan.worktreeBranch
        env["TAKO_MOVE_KIND"] = plan.kind?.rawValue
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
