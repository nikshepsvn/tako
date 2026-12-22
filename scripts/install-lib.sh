# Shell functions shared by install.sh and install-when-idle.sh, and run by InstallScriptTests
# against stand-ins. Only defines functions: sourcing it does nothing.

# Reads `ht ls --json` on stdin and prints the agents an install would interrupt, one per line;
# nothing when there are none. Resting, asleep, exited and failed agents have nothing to lose.
# IGNORE_SUBAGENTS: labels whose helper count is ignored (their state still counts).
busy_agents() {
  IGNORE="${IGNORE_SUBAGENTS:-}" /usr/bin/python3 -c '
import json, os, sys
ignore = set(os.environ.get("IGNORE", "").split())
try:
    sessions = json.load(sys.stdin)
except Exception:
    print("(Tako not answering)"); sys.exit()
for s in sessions:
    if s.get("kind") not in ("claude", "codex", "agy"):
        continue
    state = s.get("state")
    # Helpers of an agent that is asleep or gone went with it; the count is only stale.
    helpers = state == "idle" and s.get("label") not in ignore and s.get("subagents")
    if state not in ("idle", "asleep", "exited", "failed") or helpers:
        print("@%s %s%s" % (s.get("label"), state, " +subagents" if helpers else ""))
'
}

# Process ids of every running copy that shares this app's data, wherever it lives and under its
# old names. Matches the app's own executable only, not ht or an editor with the path in its
# arguments. A development copy with a data folder of its own (HT_HOME, scripts/run.sh) is left out.
running_takos() {
  # -a: pgrep leaves its own ancestors out otherwise, and this may run below a Tako.
  for PID in $(pgrep -af "^/([^ ]*/)?(Tako|Kuronami|Hyperterm)\.app/Contents/MacOS/(Tako|Kuronami|Hyperterm)( |\$)" || true); do
    ps eww -o command= -p "$PID" 2>/dev/null | grep -q " HT_HOME=" || echo "$PID"
  done
}

# wait_gone <seconds> <pid>...: 0 once none of them runs, 1 when one still does after that long.
wait_gone() {
  LEFT=$(($1 * 4)); shift
  while :; do
    STILL=""
    for PID in "$@"; do kill -0 "$PID" 2>/dev/null && STILL=1; done
    [ -z "$STILL" ] && return 0
    [ "$LEFT" -le 0 ] && return 1
    LEFT=$((LEFT - 1)); sleep 0.25
  done
}

# quit_tako <ht quit command>: asks the running Tako to quit the way its menu does, so it saves its
# list and stops its agents. 0 when it agreed, 75 when agents are mid-turn, 1 when it can't be asked.
quit_tako() {
  if ANSWER=$("$@" 2>&1); then return 0; fi
  case "$ANSWER" in
    *"in the middle of something"*) echo "${ANSWER#ht: }"; return 75 ;;
    *"malformed or oversized request"*)
      echo "The running Tako is older than 'ht quit', so macOS asks it to quit. Answer its question if it has one."
      osascript -e 'tell application id "dev.hyperterm.app" to quit' >/dev/null 2>&1 && return 0
      echo "macOS couldn't ask it. Quit Tako yourself (Command-Q)."; return 1 ;;
    *) echo "Tako couldn't be asked to quit: ${ANSWER#ht: }"; return 1 ;;
  esac
}

# stage_app <built app> <installed app>: copies the new build beside the installed one, which
# keeps running. Fails, leaving nothing behind, when the copy isn't whole.
stage_app() {
  rm -rf "$2.new"
  if cp -R "$1" "$2.new" && diff -rq "$1" "$2.new" >/dev/null 2>&1; then return 0; fi
  rm -rf "$2.new"
  return 1
}

# clear_for_rename <path>: removes it, and fails when it is still there: mv would put the app
# inside a folder left at that name and call it done.
clear_for_rename() {
  rm -rf "$1" 2>/dev/null || return 1
  if [ -e "$1" ] || [ -L "$1" ]; then return 1; fi
}

# swap_app <installed app>: puts the staged copy in its place by renaming, and keeps the old one as
# <installed app>.previous. When the new one can't be moved in, the old one goes back or stays.
swap_app() {
  [ -d "$1.new" ] || return 1
  if [ -e "$1" ]; then
    clear_for_rename "$1.previous" || return 1
    mv "$1" "$1.previous" || return 1
  fi
  mv "$1.new" "$1" && return 0
  [ -e "$1.previous" ] && mv "$1.previous" "$1"
  return 1
}

# restore_previous <installed app>: undoes swap_app. The app it replaces is kept as .failed.
restore_previous() {
  [ -d "$1.previous" ] || return 1
  clear_for_rename "$1.failed" || return 1
  mv "$1" "$1.failed" && mv "$1.previous" "$1"
}
