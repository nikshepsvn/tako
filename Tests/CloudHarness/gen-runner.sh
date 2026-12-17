#!/bin/sh
# Generates Sources/Runner/main.swift calling every test method of the given test files.
out=Sources/Runner/main.swift
{
  echo 'import Foundation'
  echo 'import XCTest'
  echo '@testable import Tako'
  echo 'var passed = 0, failed = 0'
  echo '@MainActor func run<T: XCTestCase>(_ name: String, _ make: @MainActor () -> T, _ body: @MainActor (T) async throws -> Void) async {'
  echo '  let before = XCTestShim.failures.count; let t = make(); t.setUp()'
  echo '  do { try await body(t) } catch { XCTestShim.failures.append("\(name): threw \(error)") }'
  echo '  t.tearDown()'
  echo '  if XCTestShim.failures.count == before { passed += 1; print("PASS \(name)") } else { failed += 1; print("FAIL \(name)"); for f in XCTestShim.failures[before...] { print("   \(f)") } }'
  echo '}'
  for f in "$@"; do
    awk '/final class [A-Za-z]+: XCTestCase/ { match($0, /class [A-Za-z]+/); cls = substr($0, RSTART+6, RLENGTH-6) }
         /^    func test[A-Za-z0-9_]*\(\)/ { match($0, /test[A-Za-z0-9_]*/); m = substr($0, RSTART, RLENGTH); printf "await run(\"%s.%s\", { %s() }) { try await $0.%s() }\n", cls, m, cls, m }' "$f"
  done
  echo 'print("\(passed) passed, \(failed) failed")'
  echo 'exit(failed == 0 ? 0 : 1)'
} > "$out"
