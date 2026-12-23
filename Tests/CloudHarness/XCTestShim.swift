// Minimal XCTest stand-in for machines with only the Command Line Tools (no XCTest.framework).
@_exported import Foundation

public enum XCTestShim {
    nonisolated(unsafe) public static var failures: [String] = []
    public static func fail(_ message: String, _ file: StaticString, _ line: UInt) {
        failures.append("\(("\(file)" as NSString).lastPathComponent):\(line): \(message)")
    }
}

open class XCTestCase: NSObject {
    public required override init() { super.init() }
    open func setUp() {}
    open func tearDown() {}
}

public struct XCTUnwrapError: Error {}

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTestShim.fail("XCTFail \(message)", file, line)
}
public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    do { let x = try a(), y = try b(); if x != y { XCTestShim.fail("XCTAssertEqual: \(x) != \(y) \(message())", file, line) } }
    catch { XCTestShim.fail("threw \(error)", file, line) }
}
public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    do { let x = try a(), y = try b(); if x == y { XCTestShim.fail("XCTAssertNotEqual: \(x) == \(y) \(message())", file, line) } }
    catch { XCTestShim.fail("threw \(error)", file, line) }
}
public func XCTAssertTrue(_ v: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? v()) != true { XCTestShim.fail("XCTAssertTrue \(message())", file, line) }
}
public func XCTAssertFalse(_ v: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? v()) != false { XCTestShim.fail("XCTAssertFalse \(message())", file, line) }
}
public func XCTAssertNil(_ v: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if let x = try? v() { XCTestShim.fail("XCTAssertNil: \(x) \(message())", file, line) }
}
public func XCTAssertNotNil(_ v: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? v()) == nil { XCTestShim.fail("XCTAssertNotNil \(message())", file, line) }
}
public func XCTAssertThrowsError<T>(_ v: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? v()) != nil { XCTestShim.fail("expected an error \(message())", file, line) }
}
public func XCTAssertNoThrow<T>(_ v: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    do { _ = try v() } catch { XCTestShim.fail("XCTAssertNoThrow: \(error) \(message())", file, line) }
}
public func XCTUnwrap<T>(_ v: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let x = try v() else { XCTestShim.fail("XCTUnwrap nil \(message())", file, line); throw XCTUnwrapError() }
    return x
}
public func XCTAssertThrowsError<T>(_ v: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line, _ check: (Error) -> Void = { _ in }) {
    do { _ = try v() } catch { return check(error) }
    XCTestShim.fail("XCTAssertThrowsError \(message())", file, line)
}
public func XCTAssertEqual<T: FloatingPoint>(_ a: T, _ b: T, accuracy: T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if abs(a - b) > accuracy { XCTestShim.fail("XCTAssertEqual: \(a) != \(b) \(message())", file, line) }
}
public func XCTAssertLessThan<T: Comparable>(_ a: T, _ b: T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !(a < b) { XCTestShim.fail("XCTAssertLessThan: \(a) and \(b) \(message())", file, line) }
}
public func XCTAssertGreaterThan<T: Comparable>(_ a: T, _ b: T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !(a > b) { XCTestShim.fail("XCTAssertGreaterThan: \(a) and \(b) \(message())", file, line) }
}
public func XCTAssertLessThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !(a <= b) { XCTestShim.fail("XCTAssertLessThanOrEqual: \(a) and \(b) \(message())", file, line) }
}
