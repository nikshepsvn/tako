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

    /// Trimmed from a real `GET /sandboxes/bx_xhydnee3` answer.
    static let sandboxJSON = """
    {"ok":true,"type":"sandbox.info","sandbox":{"id":"bx_xhydnee3","name":"tako-spike","state":"idle",
    "ip":"2001:41d0:8:c9c9:100::2d","sshEndpoint":"5.135.136.201:19045","ttlSeconds":3600,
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

    func testInfoParsesTheSandbox() async throws {
        BoatStubProtocol.handler = { _ in (200, Self.sandboxJSON) }
        let box = try await provider.info("bx_xhydnee3")
        XCTAssertEqual(box.id, "bx_xhydnee3")
        XCTAssertEqual(box.state, .idle)
        XCTAssertTrue(box.state.isUp)
        XCTAssertEqual(box.ip, "2001:41d0:8:c9c9:100::2d")
        XCTAssertEqual(box.sshEndpoint, "5.135.136.201:19045")
        XCTAssertEqual(box.ttlSeconds, 3600)
        XCTAssertNotNil(box.archiveAfter)
        XCTAssertEqual(BoatStubProtocol.seen.first?.method, "GET")
        XCTAssertEqual(BoatStubProtocol.seen.first?.url.path, "/api/v1/sandboxes/bx_xhydnee3")
    }

    func testLifecycleCallsUseTheDocumentedRoutes() async throws {
        try await provider.resume("bx_xhydnee3", ttlSeconds: 1200)
        try await provider.stop("bx_xhydnee3")
        try await provider.extend("bx_xhydnee3", ttlSeconds: 1200)
        try await provider.delete("bx_xhydnee3")
        let seen = BoatStubProtocol.seen
        XCTAssertEqual(seen.map(\.method), ["POST", "POST", "PATCH", "DELETE"])
        XCTAssertEqual(seen.map(\.url.path), ["/api/v1/sandboxes/bx_xhydnee3/resume", "/api/v1/sandboxes/bx_xhydnee3/stop",
                                              "/api/v1/sandboxes/bx_xhydnee3", "/api/v1/sandboxes/bx_xhydnee3"])
        XCTAssertEqual(seen[0].body?["ttlSeconds"] as? Int, 1200)
        XCTAssertEqual(seen[2].body?["ttlSeconds"] as? Int, 1200)
        XCTAssertEqual(seen[2].body?["extendOnly"] as? Bool, true, "extending never shortens the auto-stop")
        XCTAssertEqual(seen[3].headers["X-Ascii-Confirm-Delete"], "bx_xhydnee3")
    }

    func testListFiltersByLabel() async throws {
        BoatStubProtocol.handler = { _ in (200, #"{"ok":true,"sandboxes":[{"id":"bx_23456789","name":"a","state":"archived"}]}"#) }
        let boxes = try await provider.list(label: "tako-project", value: "abc")
        XCTAssertEqual(boxes.map(\.id), ["bx_23456789"])
        XCTAssertEqual(boxes.first?.state.isStopped, true)
        let query = URLComponents(url: try XCTUnwrap(BoatStubProtocol.seen.first?.url), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query, [URLQueryItem(name: "label", value: "tako-project=abc")])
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
        XCTAssertFalse(BoatProvider.isBoxID("bx_xhydnee1"), "1 isn't in boat's alphabet")
        XCTAssertTrue(BoatProvider.isBoxID("bx_xhydnee3"))
    }

    func testNoKeyNoRequest() async {
        let bare = BoatProvider(apiKey: { nil })
        await assertThrows(.noAPIKey) { _ = try await bare.info("bx_23456789") }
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
