#!/bin/sh
# Waits until every agent in the running Tako is at rest (idle, asleep, exited or failed: no turn,
# no subagents, nothing waiting on the user) for three checks in a row, then runs scripts/install.sh. Meant to run outside
# Tako's process tree (e.g. via `launchctl submit`), so quitting Tako can't kill it midway.
# Log: ~/tako-install.log. Gives up without installing after MAX_WAIT seconds.
cd "$(dirname "$0")/.." || exit 0
. scripts/install-lib.sh
LOG="$HOME/tako-install.log"
HT="$HOME/.hyperterm/bin/ht"
[ -x "$HT" ] || HT="$HOME/.tako/bin/ht"
MAX_WAIT=${MAX_WAIT:-21600}
# Labels whose subagent count is ignored (their state still counts): a session whose count is
# stuck above zero after its helpers finished would otherwise hold the install forever.
IGNORE_SUBAGENTS=${IGNORE_SUBAGENTS:-}
JOB=${JOB_LABEL:-}

log() { echo "$(date '+%H:%M:%S') $*" >> "$LOG"; }
finish() { [ -n "$JOB" ] && launchctl remove "$JOB" 2>/dev/null; exit 0; }

# Prints the agents that are still busy, one per line; nothing when all are at rest, or when no
# Tako runs at all.
busy() {
  [ -n "$(running_takos)" ] || return 0
  "$HT" ls --json 2>/dev/null | busy_agents
}

wait_until_calm() {
  calm=0; last=""
  while [ "$calm" -lt 3 ]; do
    now=$(busy)
    if [ -z "$now" ]; then calm=$((calm + 1)); else calm=0; fi
    [ "$now" != "$last" ] && [ -n "$now" ] && log "busy: $(echo "$now" | tr '\n' ' ')"
    last=$now
    if [ "$waited" -ge "$MAX_WAIT" ]; then log "gave up waiting; nothing installed"; finish; fi
    sleep 30; waited=$((waited + 30))
  done
}

log "waiting for every agent to be idle (up to $((MAX_WAIT / 3600)) h)"
waited=0
while :; do
  wait_until_calm
  log "all idle; installing"
  CODE=0
  scripts/install.sh >> "$LOG" 2>&1 || CODE=$?
  # 75: an agent started a turn while the new Tako was being built.
  [ "$CODE" -eq 75 ] || break
  log "an agent started working meanwhile; waiting again"
done
if [ "$CODE" -eq 0 ]; then
  sleep 20
  log "ht doctor after install:"
  "$HOME/.tako/bin/ht" doctor >> "$LOG" 2>&1 || log "(ht doctor didn't answer yet; run it yourself)"
else
  log "install.sh failed; the lines above say why and which Tako is in place"
fi
finish
