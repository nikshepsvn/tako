#!/bin/bash
# Builds the two apps climb.yml compares, as Release, into <outdir>/base/Tako.app and
# <outdir>/head/Tako.app. Head is the checkout as it is. Base is $BASE, else the merge base with
# origin/main (else head itself on a climb/aa… branch), plus the launch timing and main-thread
# probe when it is older than them (instrument.patch), so both sides are measured the same way.
# When both have the same sources, one build serves as both: an A/A run.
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

TREE="$OUT/base-tree"
git worktree add --detach "$TREE" "$BASE_COMMIT" >/dev/null
PROBES=(Sources/Tako/Status/LaunchTiming.swift Sources/Tako/Status/MainThreadProbe.swift)
if [ ! -f "$TREE/${PROBES[0]}" ]; then
  git -C "$TREE" apply --3way "$HERE/instrument.patch"
fi
for file in "${PROBES[@]}"; do
  cmp "$TREE/$file" "$file" || { echo "error: $file differs between the sides; regenerate scripts/climb/instrument.patch"; exit 1; }
done
# What goes into the app. libghostty isn't in git; both sides link the cached build of it.
INPUTS=(Sources Packages Resources/tako-defaults.conf Resources/tako-style.conf Resources/Mark Resources/AppIcon.icns
        project.yml Signing.xcconfig scripts/embed-cef.sh)
cmp "$TREE/scripts/build-ghosttykit.sh" scripts/build-ghosttykit.sh \
  || { echo "error: the sides use different libghostty builds, which this workflow can't compare"; exit 1; }

build() { # tree name
  local start=$SECONDS log="$OUT/build-$2.log" app
  (cd "$1" && xcodegen generate >/dev/null && xcodebuild -project Tako.xcodeproj -scheme Tako -configuration Release \
    -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO build) > "$log" 2>&1 \
    || { grep -E "error:|BUILD FAILED" "$log" | sort -u; exit 1; }
  grep -q "BUILD SUCCEEDED" "$log"
  app="$1/build/DerivedData/Build/Products/Release/Tako.app"
  codesign --force --sign - "$app" 2>/dev/null
  cp -Rc "$app" "$OUT/$2/"
  echo "built $2 in $((SECONDS - start)) s"
}
build "$ROOT" head
SAME=1
for input in "${INPUTS[@]}"; do diff -rq "$TREE/$input" "$input" >/dev/null || { SAME=0; echo "differs: $input"; }; done
if [ $SAME = 1 ]; then
  echo "both sides have the same sources: one build, measured against itself"
  cp -Rc "$OUT/head/Tako.app" "$OUT/base/"
else
  cp -Rc GhosttyKit.xcframework "$TREE/"
  cp -Rc Resources/ghostty Resources/terminfo "$TREE/Resources/"
  build "$TREE" base
fi
{
  echo "Base $(git log -1 --format='%h %s' "$BASE_COMMIT"), head $(git log -1 --format='%h %s' "$HEAD_COMMIT")."
  if [ $SAME = 1 ]; then echo "Same sources on both sides (A/A): any difference below is noise."; fi
} | tee "$OUT/sides.txt"
