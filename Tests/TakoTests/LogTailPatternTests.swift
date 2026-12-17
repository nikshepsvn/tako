import XCTest
@testable import Tako

/// `LogTail`'s patterns are `try!` statics: a typo in one would crash Tako the first time a
/// server's log is read. Touching them here crashes the test run instead, and checks they match
/// what they are for.
final class LogTailPatternTests: XCTestCase {
    private func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func testTheErrorPatternCompilesAndFindsErrors() {
        let pattern = LogTail.errorPattern
        XCTAssertTrue(matches(pattern, "TypeError: undefined is not a function"))
        XCTAssertTrue(matches(pattern, "npm ERR! missing script: dev"))
        XCTAssertTrue(matches(pattern, "thread 'main' panicked at src/main.rs"))
        XCTAssertTrue(matches(pattern, "✗ 2 tests failed"))
        XCTAssertFalse(matches(pattern, "ready in 312 ms"))
    }

    func testTheAllClearPatternCompilesAndFindsAllClear() {
        let pattern = LogTail.allClearPattern
        XCTAssertTrue(matches(pattern, "Found 0 errors."))
        XCTAssertTrue(matches(pattern, "no failures"))
        XCTAssertFalse(matches(pattern, "3 errors"))
    }
}
