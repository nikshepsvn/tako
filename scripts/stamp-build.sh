#!/bin/sh
# Writes which build this is into a built app's Info.plist: commit, date and build number. Run by
# the "Stamp build" phase (project.yml); shown in About, Settings and `ht doctor`.
# Usage: stamp-build.sh <Info.plist> <source folder>
set -eu
PLIST=$1
ROOT=$2
put() { plutil -replace "$1" -string "$2" "$PLIST"; }

put TakoBuildDate "$(date -u +%Y-%m-%d)"
if ! COMMIT=$(git -C "$ROOT" rev-parse --short=10 HEAD 2>/dev/null); then
  echo "warning: not a Git checkout, so this build doesn't say its commit"
  exit 0
fi
[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] || COMMIT="$COMMIT+"
put TakoCommit "$COMMIT"
# A shallow clone has only the last commits, so its count would be a wrong number.
if [ "$(git -C "$ROOT" rev-parse --is-shallow-repository)" = true ]; then
  echo "warning: shallow clone, so this build has no build number"
  exit 0
fi
NUMBER=$(git -C "$ROOT" rev-list --count HEAD)
put TakoBuildNumber "$NUMBER"
put CFBundleVersion "$NUMBER"
