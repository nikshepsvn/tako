#!/bin/bash
# The cloud browsers' own process with real Chromium, on a throwaway Mac: CI only
# (.github/workflows/browser-live.yml). It opens windows, changes the keyboard layout and writes the
# clipboard. The pages are this folder's, served on this machine; nothing else is opened.
#   Tests/BrowserLive/run.sh build                  the driver: Tako's sources with checks for a main
#   Tests/BrowserLive/run.sh check <Tako.app> <out>  runs them from inside a copy of the app
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
H="$ROOT/Tests/BrowserLive"
W="${LIVE_DIR:-${RUNNER_TEMP:-/tmp}/browser-live}"
[ "${CI:-}" = true ] || { echo "runs on CI only: it uses the screen, the keyboard layout and the clipboard" >&2; exit 2; }

if [ "${1:-}" = build ]; then
  set -e
  mkdir -p "$W/Sources/Tako" "$W/Sources/GhosttyKit"
  for part in Tako Shared BrowserWire; do ln -sfn "$ROOT/Sources/$part" "$W/Sources/Tako/$part"; done
  ln -sfn "$H" "$W/Sources/BrowserLive"
  # Never called: the driver has no terminals.
  curl -sSf -o "$W/Sources/GhosttyKit/ghostty.h" https://raw.githubusercontent.com/ghostty-org/ghostty/v1.3.1/include/ghostty.h
  printf 'module GhosttyKit {\n  header "ghostty.h"\n  export *\n}\n' > "$W/Sources/GhosttyKit/module.modulemap"
  cat > "$W/Package.swift" <<PKG
// swift-tools-version:6.0
import PackageDescription
let package = Package(
  name: "BrowserLive",
  platforms: [.macOS(.v15)],
  dependencies: [.package(path: "$ROOT/Packages/CefSwift")],
  targets: [
    .systemLibrary(name: "GhosttyKit", path: "Sources/GhosttyKit"),
    .target(name: "Tako", dependencies: ["GhosttyKit", .product(name: "CefSwiftUI", package: "CefSwift"), .product(name: "CefKit", package: "CefSwift")],
      exclude: ["Tako/App/Info.plist", "Tako/App/main.swift"],
      swiftSettings: [.unsafeFlags(["-swift-version", "5", "-enable-testing", "-D", "DEBUG"])]),
    .executableTarget(name: "BrowserLive", dependencies: ["Tako"], exclude: ["pages", "run.sh", "serve.py"],
      swiftSettings: [.unsafeFlags(["-swift-version", "5"])],
      linkerSettings: [.unsafeFlags(["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"])]),
  ])
PKG
  cd "$W"
  # Optimized as the app is, so that what it costs can be compared.
  exec swift build -c release --product BrowserLive
fi

[ "${1:-}" = check ] && [ -d "${2:-}" ] && [ -n "${3:-}" ] || { sed -n 2,8p "$0" >&2; exit 2; }
APP="$W/app/Tako.app" OUT="$3"
mkdir -p "$W/app" "$OUT"
OUT="$(cd "$OUT" && pwd)"
rm -rf "$APP"
ditto "$2" "$APP"
# In the app's own folder, so that it finds the framework, the helpers and Tako Browser.app as Tako does.
# In Tako's place, as Chromium finds its helpers by the program's name.
cp "$W/.build/release/BrowserLive" "$APP/Contents/MacOS/Tako"
codesign --force --sign - "$APP" || { echo "FAIL the app with the driver in it can't be signed"; exit 1; }

# Its own data, never ~/.tako; short, as sockets are in it.
export HT_HOME="$(mktemp -d /tmp/live.XXXXXX)"
HAD_TAKO=0; [ -e "$HOME/.tako" ] && HAD_TAKO=1
SERVED="$(mktemp -d "$W/served.XXXXXX")"
: > "$SERVED/hits"
/usr/bin/python3 "$H/serve.py" "$H/pages" "$SERVED" &
SERVER=$!
trap 'kill $SERVER 2>/dev/null; rm -rf "$HT_HOME"' EXIT
for _ in $(seq 100); do [ -f "$SERVED/ports" ] && break; sleep 0.1; done
read -r LIVE_SITE LIVE_SECRET < "$SERVED/ports" || { echo "FAIL the pages aren't served"; exit 1; }
export LIVE_SITE LIVE_SECRET LIVE_HITS="$SERVED/hits" LIVE_OUT="$OUT"
RESULTS="$OUT/results.txt"
: > "$RESULTS"

# Runs one check for at most so many seconds. What it prints goes to the results without home folders.
say() { sed -e "s#$HOME#~#g" -e "s#$W#<work>#g" | tee -a "$RESULTS"; }
go() { # seconds arguments...
  local limit=$1; shift
  echo "== $*" | say
  "$APP/Contents/MacOS/Tako" "$@" -browserPort 9447 > "$W/log" 2> "$W/errors" &
  local pid=$! waited=0
  while kill -0 $pid 2>/dev/null; do
    sleep 0.5; waited=$((waited + 1))
    if [ $waited -gt $((limit * 2)) ]; then echo "FAIL $* took longer than $limit seconds" >> "$W/log"; kill -9 $pid; break; fi
  done
  wait $pid 2>/dev/null; local code=$?
  say < "$W/log"
  # Killed by the limit, or by itself.
  if [ $code -gt 128 ] && [ $waited -le $((limit * 2)) ]; then echo "FAIL $* ended with signal $((code - 128))" | say; fi
  gone "$*"
  tail -c 20000 "$W/errors" | sed -e "s#$HOME#~#g" -e "s#$W#<work>#g" > "$OUT/errors-$(echo "$*" | tr ' ' '-').txt"
}

# After each one: whether its processes and folders went, and if not, what the system's log says of their end.
gone() {
  local left folders
  for _ in $(seq 12); do
    left=$(ps -axo comm= | grep -F "$APP/" | sed 's#.*/##' | sort | uniq -c | tr '\n' ' ')
    folders=$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'tako-cloud-browser-*')
    [ -z "$left$folders" ] && return
    sleep 0.5
  done
  LEFT=$((LEFT + 1))
  echo "NOTE left after $1: processes: ${left:-none}; folders: $(echo "$folders" | grep -c .)" | say
  # What was to remove them, if it is still there, and what it said.
  ps -axo pid,ppid,stat,etime,command | grep 'tako-cloud-browser-' | grep -v grep | cut -c1-200 | sed 's/^/NOTE still there: /' | say
  if [ $LEFT -le 3 ]; then
    log show --last 1m --style compact --predicate 'subsystem == "dev.tako.browser" OR eventMessage CONTAINS "Not removed" OR eventMessage CONTAINS "tako-cloud-browser-" OR (eventMessage CONTAINS "Tako Browser" AND process IN {"kernel", "launchd"})' 2>&1 | tail -25 | cut -c1-300 | sed 's/^/NOTE log: /' | say
  fi
  # Counted, and out of the way of the next one.
  [ -n "$folders" ] && echo "$folders" | tr '\n' '\0' | xargs -0 rm -rf
}
LEFT=0

go 90 page
go 180 keep
go 320 death

echo "== cost (12 seconds each; app is Tako, own is the user's browsers' way today)" | say
go 40 cost none
for round in 1 2; do
  for page in still anim canvas video; do
    # Each way goes first once.
    if [ $round = 1 ]; then ways="own cloud"; else ways="cloud own"; fi
    for way in $ways; do go 90 cost $way $page; done
  done
done
go 150 cost hidden anim

go 150 input
go 150 fence
go 600 ways

# Ended without a chance to clear up, and as Tako ends: nothing of it may be left.
for how in killed quit; do
  echo "== $how" | say
  "$APP/Contents/MacOS/Tako" stay $([ $how = quit ] && echo quit) -browserPort 9447 > "$W/log" 2>/dev/null &
  pid=$!
  for _ in $(seq 120); do grep -qE "^(STAY|FAIL)" "$W/log" && break; sleep 0.5; done
  pids=$(sed -n 's/^STAY //p' "$W/log")
  if [ -z "$pids" ]; then say < "$W/log"; echo "FAIL $how: two pages were open" | say; kill -9 $pid 2>/dev/null; continue; fi
  [ $how = killed ] && kill -9 $pid
  wait $pid 2>/dev/null
  left="$pids"
  for second in 0 1 2 3 4 5; do
    now=""
    for one in $left; do kill -0 "$one" 2>/dev/null && now="$now $one"; done
    left="$now"
    [ -z "$left" ] && break
    sleep 1
  done
  if [ -z "$left" ]; then echo "PASS $how: all $(echo $pids | wc -w | tr -d ' ') processes are gone within $second s" | say
  else echo "FAIL $how: still running after 5 s: $(ps -o comm= -p "$(echo $left | tr ' ' ',')" | sed 's#.*/##' | tr '\n' ' ')" | say; kill -9 $left 2>/dev/null; fi
  gone $how
done
[ $LEFT = 0 ] && echo "PASS no process and no folder of its was left after any of them" | say || echo "FAIL something was left after $LEFT of them" | say
if [ $HAD_TAKO = 0 ]; then [ ! -e "$HOME/.tako" ] && echo "PASS nothing made a .tako folder at home" | say || echo "FAIL something made a .tako folder at home" | say; fi

cat <<'LIST' | say
== not checked here
UNCHECKED a trackpad: phases, momentum and pinching
UNCHECKED the user's own keyboard layout and input methods
UNCHECKED two screens, and a tile moved between them
UNCHECKED VoiceOver, drag and drop and a DevTools window: not there yet
LIST
# Crashes, without anybody's folders.
for report in "$HOME"/Library/Logs/DiagnosticReports/*Tako*.ips; do
  [ -f "$report" ] && sed "s#$HOME#~#g" "$report" | head -c 60000 > "$OUT/crash-$(basename "$report")"
done
find "$OUT" -name 'errors-*' -empty -delete
echo "$(grep -c ^PASS "$RESULTS") passed, $(grep -c ^FAIL "$RESULTS") failed"
! grep -q ^FAIL "$RESULTS"
