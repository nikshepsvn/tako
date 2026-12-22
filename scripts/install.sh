#!/bin/sh
# Builds an optimized Release and installs it to /Applications/Tako.app. With TAKO_APP=<path to a
# built Tako.app> it installs that one instead, which needs no Xcode.
# Tako quits for this, which stops every agent, server and shell in it; the new app opens the
# same list and resumes each agent's conversation. It refuses while an agent is mid-turn (exit
# 75) unless given --now. The app it replaces stays as /Applications/Tako.app.previous.
set -e
cd "$(dirname "$0")/.."
. scripts/install-lib.sh
APP=/Applications/Tako.app
BUILT=build/DerivedData/Build/Products/Release/Tako.app
NOW=""
[ "${1:-}" = --now ] && NOW=--now

if [ -n "${HT_SESSION_ID:-}" ]; then
  echo "This terminal is inside Tako, so quitting Tako would stop the install halfway."
  echo "Run it from Terminal, or let it wait for your agents outside Tako:"
  echo "  launchctl submit -l dev.tako.install -- /usr/bin/env JOB_LABEL=dev.tako.install PATH=\"\$PATH\" \"$PWD/scripts/install-when-idle.sh\""
  exit 1
fi

if [ -n "${TAKO_APP:-}" ]; then
  # A finished Release, e.g. from the app workflow, on a Mac without Xcode.
  BUILT=$TAKO_APP
  if ! codesign --verify --deep --strict "$BUILT" 2>/dev/null; then
    echo "$BUILT isn't a whole, signed Tako.app; nothing was quit or replaced."
    exit 1
  fi
  echo "Installing the finished build of $(plutil -extract TakoCommit raw "$BUILT/Contents/Info.plist" 2>/dev/null || echo "an unknown commit")."
else
  xcodegen generate >/dev/null
  # A pipe would hide xcodebuild's exit status from set -e, so keep the log in a file and check it.
  BUILD_LOG=$(mktemp)
  if ! xcodebuild -project Tako.xcodeproj -scheme Tako -configuration Release \
    -derivedDataPath build/DerivedData build >"$BUILD_LOG" 2>&1; then
    grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$BUILD_LOG" | sort -u || true
    rm -f "$BUILD_LOG"
    echo "Build failed; nothing was quit or replaced."
    exit 1
  fi
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$BUILD_LOG" | sort -u || true
  rm -f "$BUILD_LOG"
fi
# macOS's App Management protection can stop this terminal from replacing an app in
# /Applications. Check before quitting anything, so a refused copy never leaves you with no app.
for OLD in "$APP" /Applications/Kuronami.app; do
  if [ -e "$OLD" ] && ! chmod u+w "$OLD/Contents" 2>/dev/null; then
    echo "macOS won't let this terminal replace $OLD."
    echo "Allow it in System Settings > Privacy & Security > App Management (turn on your terminal app),"
    echo "then run scripts/install.sh again. Tako was left running."
    exit 1
  fi
done
if ! stage_app "$BUILT" "$APP"; then
  echo "Couldn't copy the new build into /Applications (is the disk full?). Tako was left running."
  exit 1
fi

PIDS=$(running_takos)
if [ -n "$PIDS" ]; then
  # The new build's ht: the installed one may not know `quit` yet.
  CODE=0
  quit_tako "$BUILT/Contents/Resources/bin/ht" quit $NOW || CODE=$?
  if [ "$CODE" -ne 0 ]; then
    rm -rf "$APP.new"
    echo "Nothing was replaced; Tako was left running."
    exit "$CODE"
  fi
  # A new copy that finds the old one still answering its socket hands off to it and quits.
  if ! wait_gone 120 $PIDS; then
    rm -rf "$APP.new"
    echo "Tako is still running (process $(echo $PIDS)), so nothing was replaced. Quit it, then run this again."
    exit 1
  fi
fi

if ! swap_app "$APP"; then
  rm -rf "$APP.new"
  [ -e "$APP" ] && open "$APP"
  echo "Couldn't put the new app in place; the one you had is back."
  exit 1
fi
open "$APP" || true
TRIES=0
while [ -z "$(running_takos)" ] && [ "$TRIES" -lt 20 ]; do TRIES=$((TRIES + 1)); sleep 1; done
# Started isn't enough: one that crashes at launch is gone again a moment later.
sleep 5
if [ -z "$(running_takos)" ]; then
  if restore_previous "$APP"; then
    open "$APP"
    echo "The new Tako didn't stay open, so the previous one is back. The new one is $APP.failed."
  elif [ -d "$APP.previous" ]; then
    echo "The new Tako didn't stay open, and the previous one couldn't be moved back. Open it at $APP.previous."
  else
    echo "The new Tako didn't stay open, and there was no earlier one to go back to."
  fi
  exit 1
fi
rm -rf /Applications/Kuronami.app /Applications/Hyperterm.app
echo "Installed $APP. The one it replaced is $APP.previous."
