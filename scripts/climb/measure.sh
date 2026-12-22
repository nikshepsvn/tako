#!/bin/bash
# Measures how fast and how light a Tako build is: launch, idle and busy CPU, memory, latency,
# main-thread stalls, bundle size, and what its MCP servers cost an agent. Writes metrics.json.
#
#   scripts/climb/measure.sh -o outdir [-n launches] [-r rounds] [-i idle seconds] [-q] [-l] [-p seconds] Tako.app [other/Tako.app]
#
# With two apps they are measured in alternation on the same machine, as "base" and "head"
# (outdir/base/metrics.json, outdir/head/metrics.json); scripts/climb/compare.py reads both. With
# one, it is "app". About 20 minutes for two apps. -q: one short round, to try the harness itself.
# -l: also measure idle CPU over two minutes after launch.
# -p: also profile Tako (/usr/bin/sample) that long after each busy window, into outdir/*.sample.txt.
#
# Each instance has its own data folder and a stand-in `claude`, so nothing is billed. The build
# shares its preferences with the installed Tako and opens in front, and other work on the machine
# would drown the numbers, so it runs on CI only (.github/workflows/climb.yml) unless
# CLIMB_LOCAL=1.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
usage() { sed -n '2,17p' "$0"; exit 2; }
OUT="" ARGS=()
while getopts "o:n:r:i:qlp:" opt; do
  case $opt in
    o) OUT=$OPTARG ;;
    n) ARGS+=(--launches "$OPTARG") ;;
    r) ARGS+=(--rounds "$OPTARG") ;;
    i) ARGS+=(--idle "$OPTARG") ;;
    q) ARGS+=(--launches 1 --rounds 1 --idle 10 --busy 10 --probes 20) ;;
    l) ARGS+=(--late-idle) ;;
    p) ARGS+=(--sample "$OPTARG") ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$OUT" ] && [ $# -ge 1 ] && [ $# -le 2 ] || usage
if [ "${CI:-}" != true ] && [ "${CLIMB_LOCAL:-}" != 1 ]; then
  echo "measure.sh runs on CI; see its first lines (CLIMB_LOCAL=1 to run it here anyway)" >&2
  exit 2
fi
for app in "$@"; do [ -x "$app/Contents/MacOS/Tako" ] || { echo "no app at $app" >&2; exit 2; }; done
if [ $# = 2 ]; then APPS=("base=$1" "head=$2"); else APPS=("app=$1"); fi

mkdir -p "$OUT"
# Sees the window appear from outside the app, to check the app's own launch timing.
if swiftc -O "$HERE/window-watch.swift" -o "$OUT/window-watch" 2>"$OUT/window-watch.log"; then
  export CLIMB_WINDOW_WATCHER="$OUT/window-watch"
fi
export PYTHONDONTWRITEBYTECODE=1
exec python3 "$HERE/measure.py" --out "$OUT" ${ARGS[@]+"${ARGS[@]}"} "${APPS[@]}"
