import Foundation
import XCTest
@testable import Tako

/// Answers every request of a stubbed URLSession from `handler`, and keeps what was asked.
final class BoatStubProtocol: URLProtocol {
    struct Seen {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: [String: Any]?
    }

    nonisolated(unsafe) static var handler: (URLRequest) -> (Int, String) = { _ in (200, #"{"ok":true}"#) }
    nonisolated(unsafe) static var seen: [Seen] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession moves the body into a stream before it reaches a protocol.
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
        }
        let body = data.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        Self.seen.append(Seen(method: request.httpMethod ?? "", url: request.url!,
                              headers: request.allHTTPHeaderFields ?? [:], body: body))
        let (status, text) = Self.handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class BoatProviderTests: XCTestCase {
    private var provider: BoatProvider!

    override func setUp() {
        super.setUp()
        BoatStubProtocol.seen = []
        BoatStubProtocol.handler = { _ in (200, #"{"ok":true}"#) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BoatStubProtocol.self]
        provider = BoatProvider(session: URLSession(configuration: config), apiKey: { "boat_test" })
    }

    /// Trimmed from a real `GET /sandboxes/bx_abcd2345` answer.
    static let sandboxJSON = """
    {"ok":true,"type":"sandbox.info","sandbox":{"id":"bx_abcd2345","name":"tako-spike","state":"idle",
    "ip":"2001:db8::2d","sshEndpoint":"203.0.113.9:22007","ttlSeconds":3600,
    "archiveAfter":"2026-12-17T11:02:58.490Z","desktopAvailable":true,"snapshotAvailable":true}}
    """

    func testCreateSendsNameTTLLabelsAndAnIdempotencyKey() async throws {
        BoatStubProtocol.handler = { _ in (202, Self.sandboxJSON.replacingOccurrences(of: "\"idle\"", with: "\"provisioning\"")) }
        let box = try await provider.create(BoxCreateRequest(name: "tako-web", ttlSeconds: 1200, labels: ["tako-project": "abc"]))
        XCTAssertEqual(box.state, .provisioning)
        let seen = try XCTUnwrap(BoatStubProtocol.seen.first)
        XCTAssertEqual(seen.method, "POST")
        XCTAssertEqual(seen.url.absoluteString, "https://boat.dev/api/v1/sandboxes")
        XCTAssertEqual(seen.headers["Authorization"], "Bearer boat_test")
        XCTAssertNotNil(seen.headers["Idempotency-Key"])
        XCTAssertEqual(seen.body?["name"] as? String, "tako-web")
        XCTAssertEqual(seen.body?["ttlSeconds"] as? Int, 1200)
        XCTAssertEqual(seen.body?["labels"] as? [String: String], ["tako-project": "abc"])
        XCTAssertNil(seen.body?["env"], "no env unless asked")
    }

    /// A box gets none of the boat account's variables, secret files or sign-ins.
    func testNoBoxEverGetsTheAccountsEnvironment() async throws {
        BoatStubProtocol.handler = { _ in (200, Self.sandboxJSON) }
        _ = try await provider.create(BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:]))
        try await provider.resume("bx_abcd2345", ttlSeconds: 600)
        let copy = BoxCreateRequest(name: "x", ttlSeconds: 600, labels: ["tako-project": "abc"], forkOf: "bx_abcd2345")
        _ = try await provider.fork("bx_abcd2345", copy)
        XCTAssertEqual(BoatStubProtocol.seen.count, 3)
        for seen in BoatStubProtocol.seen { XCTAssertEqual(seen.body?["noEnv"] as? Bool, true, seen.url.path) }
        let fork = try XCTUnwrap(BoatStubProtocol.seen.last)
        XCTAssertEqual(fork.url.path, "/api/v1/sandboxes/bx_abcd2345/fork")
        XCTAssertEqual(fork.body?["labels"] as? [String: String], ["tako-project": "abc"], "a copy never gets its source's labels")
        XCTAssertEqual(fork.body?["ttlSeconds"] as? Int, 600)
        XCTAssertEqual(fork.headers["Idempotency-Key"], copy.idempotencyKey)
    }

    func testTheSizeGoesAlongOnlyWhenOneWasChosen() async throws {
        BoatStubProtocol.handler = { _ in (200, Self.sandboxJSON.replacingOccurrences(of: "\"name\"", with: "\"type\":\"large\",\"name\"")) }
        let box = try await provider.create(BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:], size: .large))
        XCTAssertEqual(box.size, .large)
        try await provider.resume("bx_abcd2345", ttlSeconds: 600, size: .standard)
        _ = try await provider.create(BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:]))
        XCTAssertEqual(BoatStubProtocol.seen.map { $0.body?["type"] as? String }, ["large", "default", nil])
    }

    func testTheSameRequestKeepsItsKey() async throws {
        BoatStubProtocol.handler = { _ in (200, Self.sandboxJSON) }
        let request = BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:])
        _ = try await provider.create(request)
        _ = try await provider.create(request)
        _ = try await provider.create(BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:]))
        let keys = BoatStubProtocol.seen.map { $0.headers["Idempotency-Key"] }
        XCTAssertEqual(keys[0], keys[1])
        XCTAssertNotEqual(keys[0], keys[2])
    }

    /// Every code boat documents as "ask again shortly", with the wait it names.
    func testTemporaryAnswersAreToldApart() async {
        let codes = [(409, "sandbox_restoring"), (409, "sandbox_starting"), (409, "sandbox_securing"), (409, "sandbox_stopping"),
                     (409, "idempotency_in_progress"), (503, "ssh_host_key_unavailable"), (503, "no_ready_machine"), (503, "service_unavailable")]
        for (status, code) in codes {
            BoatStubProtocol.handler = { _ in (status, #"{"ok":false,"code":"\#(code)","message":"soon","retryAfterSeconds":120}"#) }
            do {
                _ = try await provider.info("bx_abcd2345")
                XCTFail(code)
            } catch { XCTAssertEqual(error as? BoxError, .temporary(code: code, message: "soon", retryAfter: 120)) }
        }
        for (retryable, temporary) in [(true, true), (false, false)] {
            BoatStubProtocol.handler = { _ in (502, #"{"ok":false,"error":{"code":"sandbox_unresponsive","message":"m","details":{"retryable":\#(retryable)}}}"#) }
            do {
                _ = try await provider.info("bx_abcd2345")
                XCTFail("expected an error")
            } catch { XCTAssertEqual((error as? BoxError)?.isTemporary, temporary) }
        }
    }

    func testAStartedCommandIsPolledToItsEnd() async throws {
        BoatStubProtocol.handler = { _ in (202, #"{"ok":true,"processId":4021}"#) }
        let process = try await provider.start("bx_abcd2345", command: "sh -s", env: ["A": "b"], stdin: "x")
        XCTAssertEqual(process, 4021)
        XCTAssertEqual(BoatStubProtocol.seen.first?.body?["detached"] as? Bool, true)
        BoatStubProtocol.handler = { _ in (200, #"{"ok":true,"status":"running","running":true,"exitCode":null,"stdout":"","stderr":""}"#) }
        let running = try await provider.result("bx_abcd2345", process: process)
        XCTAssertNil(running)
        BoatStubProtocol.handler = { _ in (200, #"{"ok":true,"status":"exited","running":false,"exitCode":3,"stdout":"a","stderr":"b"}"#) }
        let ended = try await provider.result("bx_abcd2345", process: process)
        XCTAssertEqual(ended, BoxCommandResult(exitCode: 3, stdout: "a", stderr: "b", timedOut: false))
        XCTAssertEqual(BoatStubProtocol.seen.last?.url.path, "/api/v1/sandboxes/bx_abcd2345/commands/4021")
    }

    func testOnlyADocumentedStopIsAStop() throws {
        func box(_ fields: [String: Any]) throws -> BoxInfo {
            try BoatProvider.parseSandbox((["id": "bx_abcd2345"] as [String: Any]).merging(fields) { $1 })
        }
        for state in ["archived", "cancelled"] { XCTAssertTrue(try box(["state": state]).hasStopped, state) }
        for state in ["ready", "archiving", "error", "hibernating"] { XCTAssertFalse(try box(["state": state]).hasStopped, state) }
        XCTAssertEqual(try box(["state": "hibernating"]).state, .unknown)
        XCTAssertTrue(try box(["state": "error", "stoppedAt": "2026-12-01T10:00:00Z"]).hasStopped)
        XCTAssertFalse(try box(["state": "ready", "stoppedAt": "2026-12-01T10:00:00Z"]).hasStopped)
    }

    func testABoxIdThatIsNotOneIsRefused() {
        XCTAssertThrowsError(try BoatProvider.parseSandbox(["id": "../../x", "state": "ready"]))
    }

    func testInfoParsesTheSandbox() async throws {
        BoatStubProtocol.handler = { _ in (200, Self.sandboxJSON) }
        let box = try await provider.info("bx_abcd2345")
        XCTAssertEqual(box.id, "bx_abcd2345")
        XCTAssertEqual(box.state, .idle)
        XCTAssertTrue(box.state.isUp)
        XCTAssertEqual(box.ip, "2001:db8::2d")
        XCTAssertEqual(box.sshEndpoint, "203.0.113.9:22007")
        XCTAssertEqual(box.ttlSeconds, 3600)
        XCTAssertNotNil(box.archiveAfter)
        XCTAssertEqual(BoatStubProtocol.seen.first?.method, "GET")
        XCTAssertEqual(BoatStubProtocol.seen.first?.url.path, "/api/v1/sandboxes/bx_abcd2345")
    }

    func testLifecycleCallsUseTheDocumentedRoutes() async throws {
        try await provider.resume("bx_abcd2345", ttlSeconds: 1200)
        try await provider.stop("bx_abcd2345")
        try await provider.extend("bx_abcd2345", ttlSeconds: 1200)
        try await provider.delete("bx_abcd2345")
        let seen = BoatStubProtocol.seen
        XCTAssertEqual(seen.map(\.method), ["POST", "POST", "PATCH", "DELETE"])
        XCTAssertEqual(seen.map(\.url.path), ["/api/v1/sandboxes/bx_abcd2345/resume", "/api/v1/sandboxes/bx_abcd2345/stop",
                                              "/api/v1/sandboxes/bx_abcd2345", "/api/v1/sandboxes/bx_abcd2345"])
        XCTAssertEqual(seen[0].body?["ttlSeconds"] as? Int, 1200)
        XCTAssertEqual(seen[2].body?["ttlSeconds"] as? Int, 1200)
        XCTAssertEqual(seen[2].body?["extendOnly"] as? Bool, true, "extending never shortens the auto-stop")
        XCTAssertEqual(seen[3].headers["X-Ascii-Confirm-Delete"], "bx_abcd2345")
    }

    func testListFiltersByLabel() async throws {
        BoatStubProtocol.handler = { _ in (200, #"{"ok":true,"sandboxes":[{"id":"bx_23456789","name":"a","state":"archived"}]}"#) }
        let boxes = try await provider.list(label: "tako-project", value: "abc")
        XCTAssertEqual(boxes.map(\.id), ["bx_23456789"])
        XCTAssertEqual(boxes.first?.state.isStopped, true)
        let query = URLComponents(url: try XCTUnwrap(BoatStubProtocol.seen.first?.url), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query, [URLQueryItem(name: "label", value: "tako-project=abc"), URLQueryItem(name: "limit", value: "200")])
    }

    func testAuthorizeSSHReturnsTheHostKeyToPin() async throws {
        BoatStubProtocol.handler = { _ in
            (200, #"{"ok":true,"type":"ssh_key.configured","success":true,"machineIp":"2001:db8::2","sshUser":"user","sshEndpoint":"203.0.113.10:22001","hostKey":"ssh-ed25519 AAAAkey"}"#)
        }
        let access = try await provider.authorizeSSH("bx_23456789", publicKey: "ssh-ed25519 AAAApub me@mac")
        XCTAssertEqual(access, BoxAccess(user: "user", ip: "2001:db8::2", sshEndpoint: "203.0.113.10:22001", hostKey: "ssh-ed25519 AAAAkey"))
        XCTAssertEqual(BoatStubProtocol.seen.first?.body?["key"] as? String, "ssh-ed25519 AAAApub me@mac")
    }

    func testRunPassesSecretsAsEnvAndStdin() async throws {
        BoatStubProtocol.handler = { _ in
            (200, #"{"ok":true,"type":"command.finished","success":true,"exitCode":0,"stdout":"created\n","stderr":"","timedOut":false}"#)
        }
        let result = try await provider.run("bx_23456789", command: "sh -s", env: ["GH_TOKEN": "gho_x"], stdin: "echo hi", timeoutSeconds: 900)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout, "created\n")
        let body = try XCTUnwrap(BoatStubProtocol.seen.first?.body)
        XCTAssertEqual(body["command"] as? String, "sh -s")
        XCTAssertEqual(body["env"] as? [String: String], ["GH_TOKEN": "gho_x"])
        XCTAssertEqual(body["stdin"] as? String, "echo hi")
        XCTAssertEqual(body["timeoutSeconds"] as? Int, 600, "boat takes at most 600 s")
    }

    func testLimitsAreTheirOwnLoudError() async {
        BoatStubProtocol.handler = { _ in
            (429, #"{"ok":false,"type":"sandbox.error","status":429,"code":"limit_reached","message":"2 active sandboxes on the trial","error":{"code":"limit_reached","status":429,"details":{"retryAfter":30}}}"#)
        }
        do {
            _ = try await provider.create(BoxCreateRequest(name: "x", ttlSeconds: 600, labels: [:]))
            XCTFail("expected a limit error")
        } catch let error as BoxError {
            XCTAssertEqual(error, .limit(code: "limit_reached", message: "2 active sandboxes on the trial", retryAfter: 30))
            XCTAssertTrue(error.description.contains("2 active sandboxes"))
        } catch {
            XCTFail("unexpected \(error)")
        }
        BoatStubProtocol.handler = { _ in (403, #"{"ok":false,"code":"trial_machine_class_not_allowed","message":"needs a plan"}"#) }
        await assertThrows(.limit(code: "trial_machine_class_not_allowed", message: "needs a plan", retryAfter: nil)) {
            try await self.provider.resume("bx_23456789", ttlSeconds: 600)
        }
        BoatStubProtocol.handler = { _ in (404, #"{"ok":false,"code":"not_found","message":"no"}"#) }
        await assertThrows(.notFound("sandboxes/bx_23456789")) { _ = try await self.provider.info("bx_23456789") }
        BoatStubProtocol.handler = { _ in (409, #"{"ok":false,"code":"sandbox_resuming","message":"busy"}"#) }
        await assertThrows(.conflict(code: "sandbox_resuming", message: "busy")) {
            try await self.provider.resume("bx_23456789", ttlSeconds: 600)
        }
    }

    func testRefusesIdsOutsideBoatsAlphabet() async {
        await assertThrows(.badResponse("not a box id: ../me")) { _ = try await self.provider.info("../me") }
        XCTAssertTrue(BoatStubProtocol.seen.isEmpty, "nothing is sent for a bad id")
        XCTAssertFalse(BoatProvider.isBoxID("bx_abcd2341"), "1 isn't in boat's alphabet")
        XCTAssertTrue(BoatProvider.isBoxID("bx_abcd2345"))
    }

    func testNoKeyNoRequest() async {
        let bare = BoatProvider(apiKey: { nil })
        await assertThrows(.noAPIKey) { _ = try await bare.info("bx_23456789") }
    }

    func testTheLimitsAnswerSaysWhatTheNextStartCosts() async throws {
        BoatStubProtocol.handler = { _ in
            (200, #"{"maxActiveSandboxes":100,"activeSandboxes":3,"canStart":true,"nextStartDollars":0.05,"startLimits":{"perMinute":12,"perHour":60,"perDay":200},"#
                + #""overagePrices":{"startBrackets":[{"aboveMultiple":1,"dollars":0.03},{"aboveMultiple":2,"dollars":0.07},{"aboveMultiple":1.5,"dollars":0.05}]},"#
                + #""starts":{"minute":{"limit":12,"used":2,"remaining":10},"hour":{"used":60,"remaining":0},"day":{"limit":200,"used":70,"remaining":130}}}"#)
        }
        let read = try await provider.limits(), account = try XCTUnwrap(read)
        XCTAssertEqual(account.nextStartDollars, 0.05)
        XCTAssertEqual(account.highestStartDollars, 0.07)
        XCTAssertEqual(account.minute, .init(limit: 12, remaining: 10, used: 2))
        XCTAssertEqual(account.hour, .init(limit: 60, remaining: 0, used: 60))
        XCTAssertEqual(account.day, .init(limit: 200, remaining: 130, used: 70))
        BoatStubProtocol.handler = { _ in (200, #"{"canStart":true,"nextStartDollars":0}"#) }
        let bare = try await provider.limits()
        XCTAssertEqual(bare, BoxAccountLimits(canStart: true, nextStartDollars: 0))
        BoatStubProtocol.handler = { _ in (200, #"{"canStart":false,"nextStartDollars":null}"#) }
        let refused = try await provider.limits()
        XCTAssertNil(refused?.nextStartDollars)
    }

    /// Settings asks this of a key before saving it: only reads, and a key that may not see the
    /// account still counts.
    func testCheckingAKeyOnlyReads() async throws {
        BoatStubProtocol.handler = { request in
            request.url!.path.hasSuffix("/limits")
                ? (200, #"{"ok":true,"canStart":false,"startBlockedReason":"no plan"}"#) : (200, #"{"ok":true,"sandboxes":[]}"#)
        }
        let blocked = try await provider.checkKey()
        XCTAssertEqual(blocked, BoatProvider.KeyCheck(canStart: false, reason: "no plan"))
        XCTAssertEqual(BoatStubProtocol.seen.map(\.method), ["GET", "GET"])
        XCTAssertTrue(BoatStubProtocol.seen.allSatisfy { $0.headers["Authorization"] == "Bearer boat_test" })

        BoatStubProtocol.handler = { request in
            request.url!.path.hasSuffix("/limits")
                ? (403, #"{"ok":false,"code":"api_key_action_forbidden","message":"no"}"#) : (200, #"{"ok":true,"sandboxes":[]}"#)
        }
        let narrow = try await provider.checkKey()
        XCTAssertEqual(narrow, BoatProvider.KeyCheck())

        BoatStubProtocol.handler = { _ in (401, #"{"ok":false,"code":"unauthorized","message":"bad key"}"#) }
        await assertThrows(.unauthorized("bad key")) { _ = try await self.provider.checkKey() }
        // A sign-in page of some network answers 200 too.
        BoatStubProtocol.handler = { _ in (200, "<html>") }
        await assertThrows(.badResponse("no sandboxes list")) { _ = try await self.provider.checkKey() }
    }

    private func assertThrows(_ expected: BoxError, _ body: () async throws -> Void, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("expected \(expected)", line: line)
        } catch let error as BoxError {
            XCTAssertEqual(error, expected, line: line)
        } catch {
            XCTFail("unexpected \(error)", line: line)
        }
    }
}
