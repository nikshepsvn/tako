import Foundation
import XCTest
@testable import Tako

/// What is looked for in files and messages before they leave this Mac: everything it was, whatever
/// is around it, in time that grows with the text and no faster.
final class CarrySecretsTests: XCTestCase {
    /// Of this thread's work, so that a busy Mac doesn't count.
    private func seconds(_ body: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000_000
    }

    /// 5 MB each of what made a pattern read the same characters again and again, or might.
    private var nasty: [(name: String, data: Data)] {
        var seed: UInt64 = 7
        let noise = Data((0..<3_750_000).map { _ in seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) })
        func fill(_ text: String) -> Data { Data(String(repeating: text, count: 5_000_000 / text.utf8.count + 1).utf8.prefix(5_000_000)) }
        return [
            ("a-a-a", fill("a-")), ("dots", fill(".")),
            ("one minified line", fill("function a(b,c){return b.token=c.key,d(\"https://x.y/z\",e?1:0)};var secret=e;")),
            ("base64", noise.base64EncodedData()), ("not ASCII", fill("\u{e4} \u{f6}\u{fc} \u{6f22}\u{5b57} ")),
        ]
    }

    func testFiveMegabytesOfAnythingAreLookedThroughInAMoment() {
        let shapes = nasty
        let took = seconds { for shape in shapes { XCTAssertEqual(CarrySecrets.pieces(in: shape.data), [:], shape.name) } }
        // 0.6 s on an M-series Mac; the rest is for slower ones.
        XCTAssertLessThan(took, 2)
    }

    /// Starts of every secret there is, over and over, none of which becomes one.
    func testNoPatternReadsTheSameRunTwice() {
        let starts = ["sk-", "SG.", "SG.a", "ghp_", "glpat-", "xoxb-", "AKIA", "a://", "://a:", "://a:b", "token", "token ", "token=", "key=1", "= ", " =", "\"",
                      "eyJ", "eyJ-", "eyJaaaaaaaa.", "bearer ", "-----BEGIN ", "-----BEGIN A", "PRIVATE KEY-----", "a1", " ", "\n", "password: "]
        for start in starts {
            let text = String(repeating: start, count: 200_000 / start.utf8.count)
            let took = seconds { _ = (CarrySecrets.pieces(in: Data(text.utf8)), SecretScan.reason(text), CarrySecrets.name(text)) }
            XCTAssertLessThan(took, 2, start)
        }
    }

    private static let run = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T0"
    private static func key(_ kind: String, _ body: String) -> String { "-----BEGIN " + kind + "-----\n\(body)\n-----END " + kind + "-----" }
    /// Put together here, so that no scanner takes this file for a leak.
    private static let secrets: [(what: String, text: String)] = [
        ("a private key", key("RSA PRIVATE KEY", run)), ("a private key", key("PRIVATE KEY", run)),
        ("an API key", "sk" + "-ant-" + run), ("an API key", "sk_" + "live_" + run), ("an API key", "rk_" + "live_" + run), ("an API key", "whsec" + "_" + run),
        ("an API key", "hf" + "_" + run), ("an API key", "SG" + ".\(run).\(run)"),
        ("a GitHub or GitLab token", "ghp" + "_" + run), ("a GitHub or GitLab token", "github" + "_pat_" + run), ("a GitHub or GitLab token", "glpat" + "-" + run),
        ("an npm token", "npm" + "_" + run), ("an AWS access key", "AKIA" + "ABCDEFGH12345678"), ("an AWS access key", "ASIA" + "ABCDEFGH12345678"),
        ("a Slack token", "xoxb" + "-" + run), ("a Google API key", "AIza" + run.prefix(35)),
        ("a password in a URL", "postgres:" + "//admin:hunter22@db.test/x"), ("a password in a URL", "git+https:" + "//me:a:b:c:d:e@host"),
        ("a password or token", "token" + " = '\(run)'"), ("a password or token", "\"API_KEY\"" + ": \"\(run)==\""),
        ("a password or token", "Passwd" + "\n  :\u{a0}\(run)"), ("a password or token", "client_secret" + "=" + run), ("a password or token", "api-key'" + ":'" + run),
    ]

    func testEverySecretIsFoundWhateverIsAroundIt() {
        let long = String(repeating: "a1-", count: 1_000_000)
        for (what, text) in Self.secrets {
            for around in ["", "x = 1\n", "\u{e4}\u{6f22} ", "foo=\(Self.run.dropLast(9)) ", "sk-\(long)\n", "secret=\(long)\n"] {
                XCTAssertTrue(CarrySecrets.pieces(in: Data((around + text + " \(around)").utf8)).values.contains(what), "\(what) after \(around.prefix(12))")
            }
            XCTAssertNil(CarrySecrets.added(Data((text + "\nmore").utf8), since: Data(text.utf8)), "GitHub has it: \(what)")
        }
        // Beside another value, and with what comes before it part of a longer word.
        XCTAssertNotNil(CarrySecrets.added(Data("id=\(Self.run)my_token=\(Self.run)".utf8)))
        XCTAssertNotNil(CarrySecrets.added(Data(("token=" + Self.run).utf8), since: Data(("token=" + Self.run.dropLast()).utf8)), "another one")
    }

    func testAnotherPrivateKeyInPlaceOfTheOldOneIsNew() {
        let old = Data(Self.key("PRIVATE KEY", "MIIE" + Self.run).utf8), new = Data(Self.key("PRIVATE KEY", "MIIE" + Self.run.reversed()).utf8)
        XCTAssertEqual(CarrySecrets.added(new, since: old), "a private key")
        XCTAssertNil(CarrySecrets.added(old + Data("\n# a comment".utf8), since: old))
    }

    /// The matcher gives up on a run this long, and with it on the rest of the file.
    func testASecretOfAMillionCharactersIsOne() {
        let long = String(repeating: "a1b2", count: 500_000)
        for (what, text) in [("an API key", "sk-"), ("a password or token", "secret = "), ("a password in a URL", "https://me:")] {
            XCTAssertEqual(CarrySecrets.added(Data((text + long + "@host").utf8)), what)
        }
        XCTAssertEqual(SecretScan.reason("sk-" + long), "an API key")
    }

    func testOrdinaryCodeHoldsNone() {
        for text in ["let token: String", "function f(password: string) { return secret_key_for(token) }", "token = someVariableNameThatIsQuiteLong",
                     "https://localhost:3000/a@b", "postgres://user:password@localhost/db", "sk-short", "key = 5", "://", "=", "secret:"] {
            XCTAssertNil(CarrySecrets.added(Data(text.utf8)), text)
        }
    }

    func testMessagesAreCheckedForTheSameThingsAsBefore() {
        let run = Self.run
        for (what, text) in [("an API key", "SK" + "-" + run), ("an API key", "pk" + "_" + run), ("a GitHub token", "gho" + "_" + run), ("a GitHub token", "github" + "_pat_" + run),
                             ("an AWS access key", "AKIA" + "ABCDEFGH12345678"), ("a Slack token", "xoxp" + "-" + run), ("a Google API key", "AIza" + String(run.prefix(35))),
                             ("a private key", "-----BEGIN " + "EC PRIVATE KEY"), ("a JSON web token", "x-ey" + "J\(run).ey" + "J\(run).\(run)"),
                             ("a bearer token", "Bearer" + "  " + run), ("a password in a URL", "ftp:" + "//me:abc@host"), ("a password or token", "password" + " = abc123")] {
            XCTAssertEqual(SecretScan.reason("see \(text) there"), what, text)
        }
        XCTAssertNil(SecretScan.reason("the tests pass; the token refresh bug is fixed in auth.ts, see https://example.com/a:b"))
    }
}
