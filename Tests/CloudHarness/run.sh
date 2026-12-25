#!/bin/sh
# Cloud harness for Macs without Xcode (Command Line Tools only). It builds the whole Tako
# target with SwiftPM (libghostty unresolved at link: -undefined dynamic_lookup, never called),
# runs the Cloud and bridge XCTest classes through a tiny XCTest stand-in, and optionally drives a
# real boat box end to end. CI with Xcode runs the same tests with real XCTest.
#   Tests/CloudHarness/run.sh               unit tests
#   Tests/CloudHarness/run.sh features <repo>  five agents on two boxes it makes and deletes (at most 8 minutes, $0.25):
#                                           what travels, one upload for many, a web server, a stopped box.
#                                           <repo>: a public GitHub repo's https URL, or a checkout of one
#     LIVE_COLD=1  instead: one agent on one box that comes back in another size, so on a new machine
#     LIVE_TEN=1   instead: ten agents at once, on the three boxes Tako picks for them
#     LIVE_LINK=1  instead: approvals, MCP calls, the Mac's sleep, mosh, a killed link, a taken port, a Tako
#                  that crashes and starts again; one box
#     LIVE_MOVE=1  instead: an agent on this Mac moves to the box, works there and comes back, after two moves
#                  that fail and one refused; one box. A stand-in takes Claude's place here too
#     LIVE_BIG=1   instead: two agents in a big project with 1.2 GB of files git doesn't know; one box
#     LIVE_SEARCH=1  also, alone or with LIVE_COLD: times the two looks for unpushed work beside a real node_modules; 4 minutes longer
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
H="$ROOT/Tests/CloudHarness"
W="${HARNESS_DIR:-${TMPDIR:-/tmp}/tako-cloud-harness}"
mkdir -p "$W/Sources/Tako" "$W/Sources/GhosttyKit" "$W/Sources/XCTest" "$W/Sources/Runner" "$W/Sources/FeaturesLive"
ln -sfn "$ROOT/Sources/Tako" "$W/Sources/Tako/Tako"
ln -sfn "$ROOT/Sources/Shared" "$W/Sources/Tako/Shared"
ln -sfn "$ROOT/Sources/BrowserWire" "$W/Sources/Tako/BrowserWire"
if [ ! -f "$W/Sources/GhosttyKit/ghostty.h" ]; then
  curl -sSf -o "$W/Sources/GhosttyKit/ghostty.h" https://raw.githubusercontent.com/ghostty-org/ghostty/v1.3.1/include/ghostty.h
fi
printf 'module GhosttyKit {\n  header "ghostty.h"\n  export *\n}\n' > "$W/Sources/GhosttyKit/module.modulemap"
cp "$H/XCTestShim.swift" "$W/Sources/XCTest/XCTest.swift"
cp "$H/FeaturesLive.swift" "$W/Sources/FeaturesLive/main.swift"
cp "$H/FeaturesSupport.swift" "$H/FeaturesLink.swift" "$H/FeaturesMove.swift" "$W/Sources/FeaturesLive/"
rm -f "$W"/Sources/Runner/*Tests.swift
for t in BoatProviderTests BoxManagerTests CloudTransportTests CloudMoveTests MoveRollbackTests MoveBoxesTests BoxBootstrapTests CloudBridgeTests CloudSafetyTests CloudFastTests CloudSetupTests BridgeTests BoxPortsTests SwarmTests BoxListTests BoxWorkTests ProjectBoxesTests BoxSignInTests CloudSignInsTests CarrySupport CarryEnvTests CarryWorkTests CarryLimitsTests CarrySecretsTests CarrySetupTests GitHubAccessTests GitFixture ChromeHelperTests MessagingTestSupport; do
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
    .executableTarget(name: "FeaturesLive", dependencies: ["Tako"], swiftSettings: v5, linkerSettings: lookup),
  ])
PKG
cd "$W"
sh "$H/gen-runner.sh" Sources/Runner/*Tests.swift
# Only the live check's driver, for a Mac that can't build them (.github/workflows/app.yml).
if [ "${1:-}" = build ]; then
  exec swift build --product FeaturesLive
fi
if [ "${1:-}" = features ]; then
  : "${2:?a public GitHub repo: its https URL, or a checkout of it}"
  swift build --product FeaturesLive
  # New each time: the driver takes a folder with an earlier run's boxes for somebody else's.
  mkdir -p "$W/features"
  HT_HOME="$(mktemp -d "$W/features/home.XXXXXX")"
  export HT_HOME XCTestConfigurationFilePath=harness TAKO_CLOUD_TRANSPORT="${TAKO_CLOUD_TRANSPORT:-ssh}"
  exec .build/debug/FeaturesLive "$2"
fi
swift build --product Runner
HT_HOME="$W/home" XCTestConfigurationFilePath=harness exec .build/debug/Runner
