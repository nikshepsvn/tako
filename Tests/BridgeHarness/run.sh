#!/bin/sh
# Builds and runs the bridge harness without Xcode: the real HookServer, Bridge, RemoteAgentConfig
# and Shared MCP core, with Stubs.swift standing in for the app's store and handler.
#   Tests/BridgeHarness/run.sh            build ht (old and new), check stdio parity, run the checks
#   Tests/BridgeHarness/run.sh serve DIR  keep a bridge up for real clients (see sdk-client.mjs)
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
T=${TMPDIR:-/tmp}
OUT=${OUT:-${T%/}/tako-bridge-harness}
mkdir -p "$OUT/old"
cd "$ROOT"
# CodexAdapter's hook table and trust hash, taken from the source at build time.
python3 - "$ROOT/Sources/Tako/Launch/Agents/CodexAdapter.swift" "$OUT/CodexStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
body = src[src.index("    /// Tako's hooks: event, Codex's key for it"):src.index("    func launchCommand(for spec")]
open(sys.argv[2], "w").write("import CryptoKit\nimport Foundation\n\nstruct CodexAdapter {\n" + body + "}\n")
PY
# AgyAdapter's plugin name and hooks file, the same way.
python3 - "$ROOT/Sources/Tako/Launch/Agents/AgyAdapter.swift" "$OUT/AgyStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
body = src[src.index("    static let pluginName"):src.index("    /// Takes Tako's bin folder off PATH")]
open(sys.argv[2], "w").write("import Foundation\n\nstruct AgyAdapter {\n" + body + "}\n")
PY
# ClaudeAdapter's list of the browser's read-only tools, the same way.
python3 - "$ROOT/Sources/Tako/Launch/Agents/ClaudeAdapter.swift" "$OUT/ClaudeStub.swift" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index("    static let browserReadOnlyTools")
open(sys.argv[2], "w").write("struct ClaudeAdapter {\n" + src[start:src.index("    ]\n", start) + 6] + "}\n")
PY
swiftc -swift-version 5 -parse-as-library -Onone Tests/BridgeHarness/Stubs.swift Tests/BridgeHarness/Harness.swift "$OUT/CodexStub.swift" "$OUT/AgyStub.swift" "$OUT/ClaudeStub.swift" \
  Sources/Shared/*.swift Sources/Tako/IPC/HookServer.swift Sources/Tako/Cloud/HookSecret.swift Sources/Tako/Cloud/CloudRegistry.swift Sources/Tako/Cloud/RemoteHooks.swift Sources/Tako/Cloud/ForwardedPorts.swift Sources/Tako/IPC/Bridge.swift Sources/Tako/IPC/BridgeScope.swift Sources/Tako/IPC/RemoteAgentConfig.swift \
  Sources/Tako/IPC/Bridge+Browser.swift Sources/Tako/IPC/CallerWatch.swift \
  $(for f in Reach Proxy Helper Tools Image Agent Server; do echo Sources/Tako/Cloud/Browser/CloudBrowser$f.swift; done) \
  Sources/Tako/Cloud/Browser/DevTools*.swift Sources/Tako/Cloud/Browser/Gzip.swift Sources/Tako/Cloud/Browser/RouterAddress.swift \
  -o "$OUT/harness"
if [ "$1" = serve ]; then exec "$OUT/harness" serve "$2"; fi
# Stdio parity: the new ht mcp against the one before the shared MCP core (feat/agy, whose tool
# texts name agy too), both without Tako running.
BASE=${PARITY_BASE:-e0dd68c}
swiftc -swift-version 5 -Onone Sources/ht/*.swift Sources/Shared/*.swift -o "$OUT/ht"
rm -rf "$OUT/old/Sources"
git archive "$BASE" Sources/ht Sources/Shared | tar -x -C "$OUT/old"
swiftc -swift-version 5 -Onone "$OUT"/old/Sources/ht/*.swift "$OUT"/old/Sources/Shared/*.swift -o "$OUT/ht-old"
for BIN in ht-old ht; do
  printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"nope","arguments":{}}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"arrange_view","arguments":{"tiles":5}}}' \
    '{"jsonrpc":"2.0","id":5,"method":"bogus"}' \
    '{"jsonrpc":"2.0","id":6,"method":"ping"}' \
  | HT_SOCKET="$OUT/none.sock" HT_LABEL=alpha HT_SESSION_ID=00000000-0000-0000-0000-000000000001 "$OUT/$BIN" mcp > "$OUT/$BIN.out"
done
# Key order in JSONSerialization output varies run to run, so compare parsed; the instructions
# name each binary's own path for `ht heavy`.
python3 -c 'import json,sys; a,b=([json.loads(l.replace("ht-old heavy","ht heavy")) for l in open(f)] for f in sys.argv[1:]); print("PASS stdio ht mcp output unchanged" if a==b else "FAIL stdio ht mcp output differs"); sys.exit(a!=b)' "$OUT/ht-old.out" "$OUT/ht.out"
"$OUT/harness" "$OUT"
