#!/bin/bash
# Builds the two apps climb.yml compares, as Release, into <outdir>/base/Tako.app and
# <outdir>/head/Tako.app. Head is the checkout as it is. Base is $BASE, else the merge base with
# origin/main (else head itself on a climb/aa… branch), plus the launch timing and main-thread
# probe when it is older than them (instrument.patch), so both sides are measured the same way.
# Says so when both have the same sources: an A/A run.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=$1
mkdir -p "$OUT/base" "$OUT/head"
cd "$ROOT"
HEAD_COMMIT=$(git rev-parse HEAD)
if [ -n "${BASE:-}" ]; then
  BASE_COMMIT=$(git rev-parse --verify "origin/$BASE^{commit}" 2>/dev/null || git rev-parse --verify "$BASE^{commit}")
elif [[ "${GITHUB_REF_NAME:-}" == climb/aa* ]]; then
  BASE_COMMIT=$HEAD_COMMIT
else
  BASE_COMMIT=$(git merge-base origin/main HEAD)
fi
echo "CLIMB_BASE_COMMIT=$BASE_COMMIT
CLIMB_HEAD_COMMIT=$HEAD_COMMIT" > "$OUT/commits.env"

PROBES=(Sources/Tako/Status/LaunchTiming.swift Sources/Tako/Status/MainThreadProbe.swift)
# Both are built in the same folder, one after the other: a build carries its folder's path, so
# different ones would make the same sources differ in size.
TREE="$OUT/tree"

prepare() { # commit
  rm -rf "$TREE"
  git worktree prune
  git worktree add --detach "$TREE" "$1" >/dev/null 2>&1
  [ -f "$TREE/${PROBES[0]}" ] || git -C "$TREE" apply --3way "$HERE/instrument.patch" 2>/dev/null \
    || { echo "error: scripts/climb/instrument.patch no longer applies to $1; regenerate it"; exit 1; }
  for file in "${PROBES[@]}"; do
    cmp "$TREE/$file" "$file" || { echo "error: $file differs between the sides; regenerate scripts/climb/instrument.patch"; exit 1; }
  done
  cmp "$TREE/scripts/build-ghosttykit.sh" scripts/build-ghosttykit.sh \
    || { echo "error: the sides use different libghostty builds, which this workflow can't compare"; exit 1; }
}

build() { # name
  local start=$SECONDS log="$OUT/build-$1.log" app="$TREE/build/DerivedData/Build/Products/Release/Tako.app"
  # libghostty isn't in git; both sides link the cached build of it.
  cp -Rc GhosttyKit.xcframework "$TREE/"
  cp -Rc Resources/ghostty Resources/terminfo "$TREE/Resources/"
  (cd "$TREE" && xcodegen generate >/dev/null && xcodebuild -project Tako.xcodeproj -scheme Tako -configuration Release \
    -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build) > "$log" 2>&1 \
    || { grep -E "error:|BUILD FAILED" "$log" | sort -u; exit 1; }
  grep -q "BUILD SUCCEEDED" "$log"
  codesign --force --sign - "$app" 2>/dev/null
  cp -Rc "$app" "$OUT/$1/"
  echo "built $1 in $((SECONDS - start)) s"
}

# What goes into the app, by content.
sources() {
  (cd "$TREE" && find Sources Packages Resources project.yml Signing.xcconfig scripts/embed-cef.sh -type f -print0 \
    | LC_ALL=C sort -z | xargs -0 shasum | shasum)
}

prepare "$BASE_COMMIT"; BASE_SOURCES=$(sources); build base
prepare "$HEAD_COMMIT"; HEAD_SOURCES=$(sources); build head
{
  echo "Base $(git log -1 --format='%h %s' "$BASE_COMMIT"), head $(git log -1 --format='%h %s' "$HEAD_COMMIT")."
  if [ "$BASE_SOURCES" = "$HEAD_SOURCES" ]; then
    echo "Same sources on both sides (A/A, built twice): any difference below is noise."
  fi
} | tee "$OUT/sides.txt"
