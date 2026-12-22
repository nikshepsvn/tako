#!/bin/sh
# Cloud harness for Macs without Xcode (Command Line Tools only). It builds the whole Tako
# target with SwiftPM (libghostty unresolved at link: -undefined dynamic_lookup, never called),
# runs the Cloud and bridge XCTest classes through a tiny XCTest stand-in, and optionally drives a
# real boat box end to end. CI with Xcode runs the same tests with real XCTest.
#   Tests/CloudHarness/run.sh               unit tests
#   Tests/CloudHarness/run.sh live existing <repo>   attach to $TAKO_TEST_BOX over mosh (stops/resumes it)
#   Tests/CloudHarness/run.sh live create <repo>     create one box, ssh fallback, then delete it
#   Tests/CloudHarness/run.sh bridge <repo>    the bridge end to end on $TAKO_TEST_BOX: hooks, MCP, approvals,
#                                           poll, sleep TTL, a killed link, a taken port, a Tako restart
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
H="$ROOT/Tests/CloudHarness"
W="${HARNESS_DIR:-${TMPDIR:-/tmp}/tako-cloud-harness}"
mkdir -p "$W/Sources/Tako" "$W/Sources/GhosttyKit" "$W/Sources/XCTest" "$W/Sources/Runner" "$W/Sources/Live" "$W/Sources/BridgeLive"
ln -sfn "$ROOT/Sources/Tako" "$W/Sources/Tako/Tako"
ln -sfn "$ROOT/Sources/Shared" "$W/Sources/Tako/Shared"
if [ ! -f "$W/Sources/GhosttyKit/ghostty.h" ]; then
  curl -sSf -o "$W/Sources/GhosttyKit/ghostty.h" https://raw.githubusercontent.com/ghostty-org/ghostty/v1.3.1/include/ghostty.h
fi
printf 'module GhosttyKit {\n  header "ghostty.h"\n  export *\n}\n' > "$W/Sources/GhosttyKit/module.modulemap"
cp "$H/XCTestShim.swift" "$W/Sources/XCTest/XCTest.swift"
cp "$H/LiveDriver.swift" "$W/Sources/Live/main.swift"
cp "$H/BridgeLive.swift" "$W/Sources/BridgeLive/main.swift"
rm -f "$W"/Sources/Runner/*Tests.swift
for t in BoatProviderTests BoxManagerTests CloudTransportTests BoxBootstrapTests CloudBridgeTests CloudSafetyTests CloudFastTests CloudSetupTests BridgeTests BoxPortsTests SwarmTests BoxListTests ProjectBoxesTests BoxSignInTests CloudSignInsTests CarrySupport CarryEnvTests CarryWorkTests CarrySetupTests GitFixture ChromeHelperTests MessagingTestSupport; do
  ln -sfn "$ROOT/Tests/TakoTests/$t.swift" "$W/Sources/Runner/$t.swift"
done
cat > "$W/Package.swift" <<PKG
// swift-tools-version:6.0
import PackageDescription
let lookup: [LinkerSetting] = [.unsafeFlags(["-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup"])]
let v5: [SwiftSetting] = [.unsafeFlags(["-swift-version", "5"])]
let package = Package(
  name: "CloudHarness",
  platforms: [.macOS(.v15)],
  dependencies: [.package(path: "$ROOT/Packages/CefSwift")],
  targets: [
    .systemLibrary(name: "GhosttyKit", path: "Sources/GhosttyKit"),
    .target(name: "Tako", dependencies: ["GhosttyKit", .product(name: "CefSwiftUI", package: "CefSwift"), .product(name: "CefKit", package: "CefSwift")],
      exclude: ["Tako/App/Info.plist", "Tako/App/main.swift"],
      swiftSettings: [.unsafeFlags(["-swift-version", "5", "-enable-testing"])]),
    .target(name: "XCTest", swiftSettings: v5),
    .executableTarget(name: "Runner", dependencies: ["Tako", "XCTest"], swiftSettings: v5, linkerSettings: lookup),
    .executableTarget(name: "Live", dependencies: ["Tako"], swiftSettings: v5, linkerSettings: lookup),
    .executableTarget(name: "BridgeLive", dependencies: ["Tako"], swiftSettings: v5, linkerSettings: lookup),
  ])
PKG
cd "$W"
sh "$H/gen-runner.sh" Sources/Runner/*Tests.swift
# Only the drivers, for a Mac that can't build them (.github/workflows/app.yml).
if [ "${1:-}" = build ]; then
  swift build --product Live
  exec swift build --product BridgeLive
fi
if [ "${1:-}" = bridge ]; then
  : "${TAKO_TEST_BOX:?set TAKO_TEST_BOX to a box you may stop and start}"
  export TAKO_TEST_BOX
  swift build --product BridgeLive
  rm -rf "$W/bridge-home"; mkdir -p "$W/bridge-home"
  export HT_HOME="$W/bridge-home" XCTestConfigurationFilePath=harness TAKO_CLOUD_TRANSPORT=ssh
  # A token secret left by a run that failed halfway belongs to an older build of the driver, and
  # reading it would raise a Keychain dialog.
  security delete-generic-password -s tako-hook-secret -a "$HT_HOME" >/dev/null 2>&1 || true
  # Two launches: the first dies without cleaning up, the second picks its agent up again.
  .build/debug/BridgeLive "$2"
  exec .build/debug/BridgeLive "$2" --restarted
fi
if [ "${1:-}" = live ]; then
  swift build --product Live
  HARNESS_DIR="$W" exec python3 "$H/e2e.py" "$2" "$3"
fi
swift build --product Runner
HT_HOME="$W/home" XCTestConfigurationFilePath=harness exec .build/debug/Runner
