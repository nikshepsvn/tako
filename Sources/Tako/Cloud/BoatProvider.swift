import Foundation

/// `BoxProvider` over boat's HTTP API (https://docs.boat.dev/api/v1.md). Tako talks HTTP, never
/// the `boat` CLI, so nothing depends on the CLI being installed or signed in.
struct BoatProvider: BoxProvider {
    static let baseURL = URL(string: "https://boat.dev/api/v1")!

    let baseURL: URL
    let apiKey: @Sendable () -> String?
    let session: URLSession

    init(baseURL: URL = BoatProvider.baseURL, session: URLSession = .shared,
         apiKey: @escaping @Sendable () -> String? = { Vault.boatAPIKey() }) {
        self.baseURL = baseURL
        self.session = session
        self.apiKey = apiKey
    }

    // MARK: - Lifecycle

    func create(_ request: BoxCreateRequest) async throws -> BoxInfo {
        // Without `noEnv` boat puts the account's variables, secret files and sign-ins in the box.
        var body: [String: Any] = ["name": request.name, "ttlSeconds": request.ttlSeconds, "labels": request.labels, "noEnv": true]
        if !request.env.isEmpty { body["env"] = request.env }
        if let size = request.size { body["type"] = size.rawValue }
        // A lost answer must not bill a second box: a retry with the same key returns the first.
        let object = try await send("POST", "sandboxes", body: body, headers: ["Idempotency-Key": request.idempotencyKey])
        return try Self.sandbox(in: object)
    }

    func info(_ id: String) async throws -> BoxInfo {
        try Self.sandbox(in: try await send("GET", try Self.path(id, "")))
    }

    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws {
        var body: [String: Any] = ["ttlSeconds": ttlSeconds, "noEnv": true]
        if let size { body["type"] = size.rawValue }
        _ = try await send("POST", try Self.path(id, "/resume"), body: body)
    }

    func stop(_ id: String) async throws {
        _ = try await send("POST", try Self.path(id, "/stop"), body: [:])
    }

    /// boat names a fork itself, and never gives it the source's labels: without the request's own
    /// Tako couldn't find the box again.
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo {
        var body: [String: Any] = ["ttlSeconds": request.ttlSeconds, "labels": request.labels, "noEnv": true]
        if let size = request.size { body["type"] = size.rawValue }
        let object = try await send("POST", try Self.path(id, "/fork"), body: body, headers: ["Idempotency-Key": request.idempotencyKey])
        return try Self.sandbox(in: object)
    }

    func extend(_ id: String, ttlSeconds: Int) async throws {
        _ = try await send("PATCH", try Self.path(id, ""), body: ["ttlSeconds": ttlSeconds, "extendOnly": true])
    }

    func delete(_ id: String) async throws {
        let checked = try Self.checked(id)
        _ = try await send("DELETE", "sandboxes/\(checked)", headers: ["X-Ascii-Confirm-Delete": checked])
    }

    func list(label: String, value: String) async throws -> [BoxInfo] {
        let object = try await send("GET", "sandboxes", query: [URLQueryItem(name: "label", value: "\(label)=\(value)"),
                                                                       URLQueryItem(name: "limit", value: "200")])
        guard let rows = object["sandboxes"] as? [[String: Any]] else { throw BoxError.badResponse("no sandboxes list") }
        return try rows.map(Self.parseSandbox)
    }

    // MARK: - Account

    /// What boat says about a key that hasn't been used yet.
    struct KeyCheck: Equatable, Sendable {
        /// Whether the account may start a box now; nil when the key may not ask.
        var canStart: Bool?
        var reason: String?
    }

    /// Asks boat whether it takes the key, with the request Tako makes first for any project: it
    /// only reads, and costs nothing. Throws boat's own answer when it doesn't.
    func checkKey() async throws -> KeyCheck {
        _ = try await list(label: BoxManager.macKey, value: CloudSettings.macID)
        let limits = try await limits()
        return KeyCheck(canStart: limits?.canStart, reason: limits?.reason)
    }

    func limits() async throws -> BoxAccountLimits? {
        do {
            // Starts wait for this answer, and the user is asked when it doesn't come.
            let limits = try await send("GET", "limits", timeout: 10)
            let starts = limits["starts"] as? [String: Any], included = limits["startLimits"] as? [String: Any]
            func window(_ name: String, _ plan: String) -> BoxAccountLimits.Window {
                let window = starts?[name] as? [String: Any]
                return .init(limit: window?["limit"] as? Int ?? included?[plan] as? Int, remaining: window?["remaining"] as? Int,
                             used: window?["used"] as? Int)
            }
            let prices = (limits["overagePrices"] as? [String: Any])?["startBrackets"] as? [[String: Any]] ?? []
            return BoxAccountLimits(mostBoxes: limits["maxActiveSandboxes"] as? Int, activeBoxes: limits["activeSandboxes"] as? Int,
                                    canStart: limits["canStart"] as? Bool,
                                    reason: limits["startBlockedReason"] as? String ?? limits["blockedReason"] as? String,
                                    minute: window("minute", "perMinute"), hour: window("hour", "perHour"), day: window("day", "perDay"),
                                    nextStartDollars: limits["nextStartDollars"] as? Double,
                                    highestStartDollars: prices.compactMap { $0["dollars"] as? Double }.max())
        } catch BoxError.http(status: 403, _, _) {
            // A key limited to boxes can't read the account, and doesn't need to.
            return nil
        }
    }

    // MARK: - Access

    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess {
        let object = try await send("POST", try Self.path(id, "/sshkey"), body: ["key": publicKey])
        return BoxAccess(user: object["sshUser"] as? String ?? "user",
                         ip: object["machineIp"] as? String,
                         sshEndpoint: object["sshEndpoint"] as? String,
                         hostKey: object["hostKey"] as? String)
    }

    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult {
        var body: [String: Any] = ["command": command, "timeoutSeconds": max(1, min(600, timeoutSeconds))]
        if !env.isEmpty { body["env"] = env }
        if let stdin { body["stdin"] = stdin }
        let object = try await send("POST", try Self.path(id, "/commands"), body: body,
                                    timeout: TimeInterval(timeoutSeconds + 75))
        return BoxCommandResult(exitCode: object["exitCode"] as? Int,
                                stdout: object["stdout"] as? String ?? "",
                                stderr: object["stderr"] as? String ?? "",
                                timedOut: object["timedOut"] as? Bool ?? false)
    }

    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int {
        var body: [String: Any] = ["command": command, "detached": true]
        if !env.isEmpty { body["env"] = env }
        if let stdin { body["stdin"] = stdin }
        let object = try await send("POST", try Self.path(id, "/commands"), body: body, timeout: 135)
        guard let process = object["processId"] as? Int else { throw BoxError.badResponse("no processId for a started command") }
        return process
    }

    func status(_ id: String, process: Int) async throws -> BoxCommandStatus {
        let object = try await send("GET", try Self.path(id, "/commands/\(process)"))
        switch object["status"] as? String {
        case "running": return .running(stdout: object["stdout"] as? String ?? "")
        case "exited":
            return .done(BoxCommandResult(exitCode: object["exitCode"] as? Int, stdout: object["stdout"] as? String ?? "",
                                          stderr: object["stderr"] as? String ?? "", timedOut: false))
        case "lost": throw BoxError.command("the box lost track of the command, most likely because it restarted")
        case let other: throw BoxError.badResponse("command status \(other ?? "missing")")
        }
    }

    func cancel(_ id: String, process: Int) async throws {
        _ = try await send("DELETE", try Self.path(id, "/commands/\(process)"))
    }

    // MARK: - Requests

    /// Builds the request; separate so tests can check method, path, headers and body.
    func request(_ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:],
                 query: [URLQueryItem] = [], timeout: TimeInterval = 60) throws -> URLRequest {
        guard let key = apiKey(), !key.isEmpty else { throw BoxError.noAPIKey }
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { components?.queryItems = query }
        guard let url = components?.url else { throw BoxError.badResponse("bad path \(path)") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        }
        return request
    }

    private func send(_ method: String, _ path: String, body: [String: Any]? = nil, headers: [String: String] = [:],
                      query: [URLQueryItem] = [], timeout: TimeInterval = 60) async throws -> [String: Any] {
        let request = try request(method, path, body: body, headers: headers, query: query, timeout: timeout)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw BoxError.transport(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
        return try Self.decode(status: status, data: data, retryAfter: retryAfter, path: path)
    }

    /// The envelope: `ok` and the HTTP status decide success; failures become a `BoxError`
    /// carrying boat's own code and message.
    static func decode(status: Int, data: Data, retryAfter: Int?, path: String) throws -> [String: Any] {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (200..<300).contains(status), object["ok"] as? Bool != false { return object }
        let nested = object["error"] as? [String: Any]
        let code = object["code"] as? String ?? nested?["code"] as? String ?? "http_\(status)"
        let message = object["message"] as? String ?? nested?["message"] as? String
            ?? String(decoding: data.prefix(200), as: UTF8.self)
        let details = nested?["details"] as? [String: Any]
        let retry = retryAfter ?? details?["retryAfter"] as? Int ?? object["retryAfterSeconds"] as? Int
            ?? nested?["retryAfterSeconds"] as? Int ?? details?["retryAfterSeconds"] as? Int
        if isTemporary(code, details: details) { throw BoxError.temporary(code: code, message: message, retryAfter: retry) }
        if status == 429, code == "rate_limited", let retry {
            let limit = object["limit"] as? Int ?? nested?["limit"] as? Int ?? details?["limit"] as? Int
            let window = object["window"] as? String ?? nested?["window"] as? String ?? details?["window"] as? String
            throw BoxError.startRate(limit: limit, window: window, retryAfter: retry)
        }
        switch status {
        case 401: throw BoxError.unauthorized(message)
        case 404: throw BoxError.notFound(path)
        case 429, 402: throw BoxError.limit(code: code, message: message, retryAfter: retry)
        case 403 where code.hasPrefix("trial_") || code.contains("plan") || code == "org_suspended":
            throw BoxError.limit(code: code, message: message, retryAfter: nil)
        case 400 where code.hasPrefix("trial_"):
            throw BoxError.limit(code: code, message: message, retryAfter: nil)
        case 409: throw BoxError.conflict(code: code, message: message)
        default: throw BoxError.http(status: status, code: code, message: message)
        }
    }

    /// The codes boat documents as "ask again shortly" (docs.boat.dev/api/v1.md, readiness.md,
    /// ssh-access.md). `sandbox_resuming` isn't here: for a resume it means "already on its way".
    private static let temporaryCodes: Set<String> = [
        "sandbox_restoring", "sandbox_starting", "sandbox_securing", "sandbox_stopping", "idempotency_in_progress",
        "ssh_host_key_unavailable", "no_ready_machine", "service_unavailable",
    ]

    private static func isTemporary(_ code: String, details: [String: Any]?) -> Bool {
        if temporaryCodes.contains(code) { return true }
        return ["sandbox_direct_failed", "sandbox_unresponsive"].contains(code) && details?["retryable"] as? Bool == true
    }

    static func sandbox(in object: [String: Any]) throws -> BoxInfo {
        guard let sandbox = object["sandbox"] as? [String: Any] else { throw BoxError.badResponse("no sandbox in answer") }
        return try parseSandbox(sandbox)
    }

    static func parseSandbox(_ sandbox: [String: Any]) throws -> BoxInfo {
        guard let id = sandbox["id"] as? String else { throw BoxError.badResponse("sandbox without id") }
        // Ids name files and ssh aliases on this Mac.
        _ = try checked(id)
        let state = (sandbox["state"] as? String).flatMap(BoxState.init(rawValue:)) ?? .unknown
        let failure = sandbox["error"] as? String ?? (sandbox["error"] as? [String: Any])?["message"] as? String
        return BoxInfo(id: id, name: sandbox["name"] as? String ?? id, state: state,
                       ip: sandbox["ip"] as? String, sshEndpoint: sandbox["sshEndpoint"] as? String,
                       ttlSeconds: sandbox["ttlSeconds"] as? Int, archiveAfter: (sandbox["archiveAfter"] as? String).flatMap(parseDate),
                       labels: sandbox["labels"] as? [String: String] ?? [:],
                       dataExpiredAt: (sandbox["dataExpiredAt"] as? String).flatMap(parseDate),
                       billingMultiplier: sandbox["billingMultiplier"] as? Double, failure: failure,
                       stoppedAt: (sandbox["stoppedAt"] as? String).flatMap(parseDate),
                       size: (sandbox["type"] as? String).flatMap(BoxSize.init(rawValue:)))
    }

    private static func parseDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// Ids go into URL paths and shell lines: only boat's own alphabet passes.
    static func checked(_ id: String) throws -> String {
        guard isBoxID(id) else { throw BoxError.badResponse("not a box id: \(id)") }
        return id
    }

    static func path(_ id: String, _ suffix: String = "") throws -> String {
        "sandboxes/" + (try checked(id)) + suffix
    }

    static func isBoxID(_ id: String) -> Bool {
        id.range(of: "^bx_[23456789abcdefghjkmnpqrstuvwxyz]{8}$", options: .regularExpression) != nil
    }
}
