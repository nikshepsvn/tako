import Foundation

/// The box's side of what travels from the Mac: unpacks the parcels CarryUpload left in RAM and
/// puts their files in place. It runs inside the setup script, under its lock, once the clone and
/// the agent's worktree exist and before the agent starts (`step`), or on its own when the user
/// answers about env files after that (`late`).
///
/// The rule for every file: Tako replaces only what Tako put there. `~/.tako/carry/<name>` holds
/// the last parcel (new worktrees get their env files from it) and `sent`, the hash of every
/// version ever sent; a file on the box whose hash isn't among them is somebody's work and stays.
/// What goes wrong here is a note for the pane. Only a commit that the Mac's work needs and the box
/// can't get ends the setup.
///
/// Says "carried-<kind>" for each parcel that is in place, and "missing-<kind>" for env files or
/// setup that weren't there whole: the Mac then sends them once more, to this agent alone.
enum BoxCarry {
    /// What to unpack: "<kind>:<sha256>:<parts>", with ":shared" after it when agents that start
    /// together use one copy; separated by spaces. The hashes are of what the
    /// parcels hold, so they too travel as a variable and not in the command, which boat keeps.
    static let variable = "TAKO_CARRY"

    /// By kind too: env files and setup that are both empty have the same hash.
    static func sharedFolder(_ kind: CarryParcel.Kind, _ digest: String) -> String { "shared-\(kind.rawValue)-\(digest)" }

    /// Succeeds when an agent that joins an upload finished a while ago can still use it: its last
    /// part is there, or an agent before it has put the files in the store.
    static let isThere = #"""
    [ "$(cat "$HOME/.tako/carry/$TAKO_STORE/parcel" 2>/dev/null)" = "$TAKO_DIGEST" ] ||
      [ -f "${TAKO_SHM_DIR:-/dev/shm}/tako-carry/$TAKO_FOLDER/part.$TAKO_PART" ]
    """#

    static func question(_ parcel: CarryParcel, parts: String, project: String) -> [String: String] {
        let store = parcel.kind == .env ? "env-" + project : parcel.kind.rawValue
        return ["TAKO_STORE": store, "TAKO_DIGEST": parcel.digest, "TAKO_PART": parts,
                "TAKO_FOLDER": sharedFolder(parcel.kind, parcel.digest) + "/" + parcel.kind.rawValue]
    }

    static func environment(_ parcels: [String]) -> [String: String] {
        parcels.isEmpty ? [:] : [variable: parcels.joined(separator: " ")]
    }

    /// Needs `$shm`, `$s` (the tmux session) and `$repo` (the clone). In a subshell: its variables
    /// are its own, it must not read the launcher on stdin, and git's background jobs must not
    /// keep the setup's lock.
    static let step = "(\n" + functions + #"""

    for item in ${TAKO_CARRY:-}; do
      kind=${item%%:*}; rest=${item#*:}; sum=${rest%%:*}; rest=${rest#*:}
      shared=""
      case "$rest" in *:shared) shared="$shm/tako-carry/shared-$kind-$sum"; rest=${rest%:shared} ;; esac
      # An agent that started a moment earlier brought the same.
      case "$kind" in
        setup) has setup "$sum" && { refill_setup; echo carried-setup; continue; } ;;
        env) [ -z "${TAKO_SESSION_ENV:-}" ] && has "env-$name" "$sum" && { place_env; echo carried-env; continue; } ;;
      esac
      unpack "$kind" "$sum" "$rest" || {
        case "$kind" in
          work) echo "note: This Mac's unpushed work arrived incomplete, so the agent starts from what is on GitHub." ;;
          env) echo missing-env
               if [ -n "${TAKO_SESSION_ENV:-}" ]; then echo "the approved env files arrived incomplete" > "$carry.lacks"
               elif [ -d "$HOME/.tako/carry/env-$name" ]; then place_env; fi ;;
          *) echo "missing-$kind" ;;
        esac
        continue
      }
      case "$kind" in
        work) work ;;
        setup) place_setup "$sum" ;;
        env) if [ -n "${TAKO_SESSION_ENV:-}" ]; then
               session_env || { rm -rf "$shm/tako-env-$s"; echo "the approved env files could not be placed" > "$carry.lacks"; }
             else place_env "$sum"; fi ;;
      esac
    done
    # Work stays for the agents still to come; env files and setup are in the store by now.
    find "$shm/tako-carry" -mindepth 1 -maxdepth 1 -name 'shared-*' -mmin +60 -exec rm -rf {} + 2>/dev/null
    case " ${TAKO_CARRY:-}" in *" env:"*) ;; *) [ -z "${TAKO_SESSION_ENV:-}" ] && [ -d "$HOME/.tako/carry/env-$name" ] && place_env ;; esac
    case " ${TAKO_CARRY:-}" in *" setup:"*) ;; *) [ -d "$HOME/.tako/carry/setup" ] && refill_setup ;; esac
    rm -rf "$carry" "$carry.lists"
    ) </dev/null 8>&- 9>&-
    """#

    /// `step` for a box that is set up already.
    static let late = #"""
    #!/bin/sh
    shm="${TAKO_SHM_DIR:-/dev/shm}"
    s="$TAKO_SESSION"
    repo="$HOME/work/$TAKO_REPO_NAME"
    [ -d "$repo/.git" ] || { echo "the box has no clone yet" >&2; exit 1; }
    exec 9>"$shm/tako-setup.lock"
    flock -w 300 9 || { echo "the box is being set up" >&2; exit 1; }

    if [ -n "${TAKO_SESSION_ENV:-}" ]; then
      tmux has-session -t "=$s" 2>/dev/null || { rm -rf "$shm/tako-carry/$s"; exit 1; }
      rm -f "$shm/tako-carry/$s.lacks"
    fi

    """# + step

    private static let functions = #"""
    carry="$shm/tako-carry/$s"
    name=$(basename "$repo")
    hash_of() { sha256sum < "$1" 2>/dev/null | cut -c1-64; }

    # Whether store $1 holds parcel $2, with every file of it in place.
    has() { [ "$(cat "$HOME/.tako/carry/$1/parcel" 2>/dev/null)" = "$2" ]; }

    # The parts of one parcel, checked as a whole before any of it is looked at.
    unpack() (
      umask 077
      from="${shared:-$carry}/$1"
      mkdir -p "$carry/$1" && cd "$carry/$1" 2>/dev/null || exit 1
      i=1
      : > all
      while [ "$i" -le "$3" ]; do
        cat "$from/part.$i" >> all 2>/dev/null || exit 1
        [ -n "$shared" ] || rm -f "$from/part.$i"
        i=$((i + 1))
      done
      [ "$(hash_of all)" = "$2" ] && tar -xf all && rm -f all
    )

    # Makes an unpacked parcel the current one of store $1. $store/gone lists what it no longer has.
    keep_parcel() {
      store="$HOME/.tako/carry/$1"
      ( umask 077; mkdir -p "$store" && touch "$store/sent" "$store/index" ) || return 1
      chmod 700 "$HOME/.tako/carry" "$store"
      rm -f "$store/parcel"
      cut -d' ' -f3- "$2/index" > "$store/paths"
      cut -d' ' -f3- "$store/index" | grep -vxF -f "$store/paths" > "$store/gone"
      [ -s "$store/paths" ] || cut -d' ' -f3- "$store/index" > "$store/gone"
      cut -d' ' -f1,3- "$2/index" >> "$store/sent" && sort -u -o "$store/sent" "$store/sent" || return 1
      rm -rf "$store/f"
      mkdir -p "$2/f" && cp -R "$2/f" "$store/f" && cp "$2/index" "$store/index" && chmod -R go= "$store"
    }

    # Parcel $1 is in place, unless a file of it couldn't be stored: then it is sent again.
    placed() {
      [ -s "$carry.lists/failed" ] && return 0
      ( umask 077; echo "$1" > "$store/parcel" )
      [ -z "$shared" ] || rm -rf "$shared"
    }

    # Whether the file at $1, sent as path $2, is one Tako put there.
    ours() { [ -f "$1" ] && grep -qxF -e "$(hash_of "$1") $2" "$store/sent"; }

    # What happened to which file, for the notes: one list per word, one path a line.
    list() { mkdir -p "$carry.lists" && printf '%s\n' "$2" >> "$carry.lists/$1"; }
    say_list() {
      [ -s "$carry.lists/$1" ] || return 0
      echo "note: $2: $(awk '!seen[$0]++ { printf "%s%s", sep, $0; sep = ", " }' "$carry.lists/$1" | cut -c1-600)$3"
    }

    # Puts file $2 (hash $3, mode $4) under folder $1, unless what is there is somebody's.
    put() {
      to="$1/$2"
      if [ -e "$to" ] || [ -L "$to" ]; then
        [ -f "$to" ] && [ "$(hash_of "$to")" = "$3" ] && { [ -L "$to" ] || chmod "$4" "$to"; return 0; }
        ours "$to" "$2" || { list kept "$2"; return 0; }
      fi
      folder=$(dirname "$to")
      mkdir -p "$folder" 2>/dev/null || { list failed "$2"; return 0; }
      # A linked folder could lead out of here.
      case "$(cd "$folder" && pwd -P)/" in "$(cd "$1" && pwd -P)/"*) ;; *) list failed "$2"; return 0 ;; esac
      ( umask 077; cp "$store/f/$3" "$to.tako-tmp" && chmod "$4" "$to.tako-tmp" && mv -f "$to.tako-tmp" "$to" ) 2>/dev/null \
        || { rm -f "$to.tako-tmp"; list failed "$2"; }
    }

    # Takes back, under folder $1, what the Mac no longer sends, unless it was changed here.
    take_back() {
      while IFS= read -r path; do
        [ -n "$path" ] && ours "$1/$path" "$path" && rm -f "$1/$path" && list removed "$path"
      done < "$store/gone"
    }

    place_setup() {
      rm -rf "$carry.lists"
      keep_parcel setup "$carry/setup" || { echo "note: the box couldn't store your agent setup."; return; }
      take_back "$HOME"
      while IFS= read -r line; do
        sum=${line%% *}; rest=${line#* }
        put "$HOME" "${rest#* }" "$sum" "${rest%% *}"
      done < "$store/index"
      say_list kept "Of your agent setup, the box keeps its own version of" ". Delete one there to get this Mac's with the next start."
      say_list failed "The box couldn't store these of your agent setup" "."
      placed "$1"
      [ -f "$store/parcel" ] && echo carried-setup
    }

    # With nothing new from the Mac: only what is missing here.
    refill_setup() {
      store="$HOME/.tako/carry/setup"
      while IFS= read -r line; do
        sum=${line%% *}; rest=${line#* }; path=${rest#* }
        [ -e "$HOME/$path" ] || put "$HOME" "$path" "$sum" "${rest%% *}"
      done < "$store/index"
    }

    # Git must not pick an env file up. The clone's own exclude file is read by all its worktrees.
    ignored() {
      git -C "$1" ls-files --error-unmatch -- ":(literal)$2" >/dev/null 2>&1 && return 1
      printf '%s\n' "$2" | git -C "$1" check-ignore -q --stdin && return 0
      mkdir -p "$repo/.git/info"
      printf '/%s\n' "$(printf '%s' "$2" | sed 's/[][\\*? ]/\\&/g')" >> "$repo/.git/info/exclude"
      printf '%s\n' "$2" | git -C "$1" check-ignore -q --stdin
    }

    # The link may survive closing a tab, its contents live only in the session's RAM folder.
    session_env() (
      umask 077
      top="$repo/$TAKO_WT_PATH"
      ram="$shm/tako-env-$s"
      [ -n "$TAKO_WT_PATH" ] && [ ! -L "$ram" ] && mkdir -p "$ram" || exit 1
      case "$(cd "$top" && pwd -P)/" in "$(cd "$repo" && pwd -P)/"*) ;; *) exit 1 ;; esac
      while IFS= read -r line; do
        sum=${line%% *}; rest=${line#* }; path=${rest#* }
        target="$top/$path"
        parent=$(dirname "$target")
        ignored "$top" "$path" && mkdir -p "$parent" || exit 1
        case "$(cd "$parent" && pwd -P)/" in "$(cd "$top" && pwd -P)/"*) ;; *) exit 1 ;; esac
        key=$(printf '%s\n%s' "$TAKO_WT_PATH" "$path" | sha256sum | cut -c1-64)
        rm -f "$ram/$key.new" && cp "$carry/env/f/$sum" "$ram/$key.new" && mv -f "$ram/$key.new" "$ram/$key" || exit 1
        [ "$(readlink "$target")" = "$ram/$key" ] || ln -s "$ram/$key" "$target" || exit 1
      done < "$carry/env/index"
      echo carried-env
    )

    # The clone and every worktree of it, whoever made them. $1: the parcel, if one was unpacked.
    place_env() {
      rm -rf "$carry.lists"
      store="$HOME/.tako/carry/env-$name"
      if [ -n "${1:-}" ]; then
        keep_parcel "env-$name" "$carry/env" || { echo "note: the box couldn't store the env files."; return; }
      else
        : > "$store/gone"
      fi
      ( umask 077; git -C "$repo" worktree list --porcelain | sed -n 's/^worktree //p' > "$store/places" )
      while IFS= read -r place; do
        [ -d "$place" ] || continue
        grep -Fqx -e "$place" "$repo/.git/tako-session-env" 2>/dev/null && continue
        take_back "$place"
        while IFS= read -r line; do
          sum=${line%% *}; rest=${line#* }; path=${rest#* }
          if ignored "$place" "$path"; then put "$place" "$path" "$sum" 600; else list open "$path"; fi
        done < "$store/index"
      done < "$store/places"
      # A file changed here is news only when this Mac has a newer one.
      [ -n "${1:-}" ] && say_list kept "Changed on the box, so this Mac's version didn't replace it" ". Delete it there to get this Mac's with the next start."
      say_list open "Not put on the box, because git there would commit it" "."
      say_list failed "The box couldn't store" "."
      say_list removed "No longer sent, so removed from the box" "."
      [ -n "${1:-}" ] || return 0
      placed "$1"
      [ -f "$store/parcel" ] && echo carried-env
      return 0
    }

    # The Mac's commits and uncommitted changes, onto the agent's own branch: only where nothing
    # has been done yet, and only if the result is exactly what the Mac has.
    work() (
      from="$carry/work"
      top="$repo${TAKO_WT_PATH:+/$TAKO_WT_PATH}"
      cd "$top" 2>/dev/null || { echo "note: this Mac's work isn't on the box: the agent's folder is missing."; exit; }
      stays() { echo "note: This Mac's unpushed work isn't on the box: $1. The agent has what is there: $(git log -1 --format='%h %s' | cut -c1-80)."; exit; }
      mark="$(git rev-parse --absolute-git-dir)/tako-carried-$s"
      [ -f "$mark" ] && { echo carried-work; exit; }
      commit=$(sed -n 1p "$from/head"); tree=$(sed -n 2p "$from/head"); branch=$(sed -n 3p "$from/head")
      before=$(git rev-parse -q --verify 'HEAD^{commit}') || stays "its folder there has no commit"
      only_here() { [ "$(git rev-list --count "$1" --not --remotes=origin 2>/dev/null)" != 0 ]; }
      [ -z "$(git status --porcelain 2>&1 | head -n 1)" ] && ! only_here HEAD || stays "the agent's folder there already holds work"
      was=$(git symbolic-ref -q --short HEAD)
      if [ -z "${TAKO_WT_PATH:-}" ]; then
        # The clone itself, which agents without a worktree share.
        tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -q '^tako-' && stays "other agents may be using the same folder. An agent with its own worktree gets it"
        if [ -n "$branch" ] && [ "$branch" != "$was" ]; then
          if git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
            only_here "refs/heads/$branch" && stays "branch $branch there has commits of its own"
            git checkout -q "$branch" -- 2>/dev/null || stays "branch $branch couldn't be opened there"
          else
            git checkout -q -b "$branch" 2>/dev/null || stays "branch $branch couldn't be made there"
          fi
        fi
      fi
      start=$(git rev-parse HEAD)
      # The folder was clean and on commits GitHub has, so going back loses nothing.
      drop_refs() { git for-each-ref --format='%(refname)' refs/tako/need "refs/tako/carry/$s" | while IFS= read -r ref; do git update-ref -d "$ref"; done; }
      back() {
        git reset -q --hard "$start"
        [ -z "$was" ] || [ "$was" = "$(git symbolic-ref -q --short HEAD)" ] || git checkout -q "$was" --
        drop_refs
      }
      undo() { back; stays "$1"; }
      # The commits this work is on, from GitHub (`ask_server` is the setup's). Without them the agent
      # would work on other code than this Mac's, so it isn't started: the setup reads why.
      get() {
        have "$1" || ask_server fetch -q --no-tags origin "$1:$2" || { ! refused && ask_server fetch -q --no-tags origin "$1:$2"; } && return
        back
        echo "its work $3 commit $(printf '%.8s' "$1"), which the box doesn't have and couldn't get from GitHub: $said" > "$carry.lacks"
        exit
      }
      have() { git cat-file -e "$1^{commit}" 2>/dev/null; }
      while IFS= read -r need; do
        get "$need" "refs/tako/need/$need" "builds on"
      done < "$from/needs"
      if [ -f "$from/commits" ]; then
        git fetch -q --no-tags "$from/commits" "HEAD:refs/tako/carry/$s" 2>/dev/null || undo "git there couldn't read the commits"
      else
        get "$commit" "refs/tako/carry/$s" "is on"
      fi
      have "$commit" && git reset -q --keep "$commit" 2>/dev/null || undo "git there couldn't switch to commit $(printf '%.8s' "$commit")"
      if [ -s "$from/changes" ]; then
        git apply --index --binary --whitespace=nowarn "$from/changes" 2>/dev/null || undo "the uncommitted changes didn't apply"
      fi
      [ "$(git rev-parse HEAD)" = "$commit" ] && [ "$(git write-tree)" = "$tree" ] && git diff --quiet || undo "what arrived isn't what this Mac has"
      # Uncommitted here as it was there.
      git reset -q
      drop_refs
      echo "$commit $tree" > "$mark"
      echo carried-work
    )
    """#
}
