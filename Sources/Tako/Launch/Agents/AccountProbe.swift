import Foundation

/// Asks a CLI how much of one account's plan is used, without an agent and without a turn, by the
/// CLI's own documented report. The CLI signs itself in; Tako never opens its sign-in.
/// - Claude: `/usage` as a prompt, whose report is structured since 2.1.273.
/// - Codex: `account/rateLimits/read` to its app-server over stdio.
/// - agy: `agy usage --json`.
enum AccountProbe {
    enum Problem: Error, Equatable {
        case notInstalled
        /// A Claude without the structured report, where `/usage` might be taken as a question.
        case tooOld
        case noAnswer
        /// It answered, and this sign-in has no plan limits or can't read them.
        case noPlanLimits

        func words(_ kind: SessionKind) -> String {
            switch self {
            case .notInstalled: return "\(kind.displayName) isn't installed"
            case .tooOld: return "Update Claude Code to read usage here (needs 2.1.273 or later)"
            case .noAnswer: return "\(kind.displayName) didn't answer. Try again, or sign in again if it keeps failing"
            case .noPlanLimits: return "\(kind.displayName) reports no plan limits for this sign-in"
            }
        }
    }

    /// Blocks while the CLI answers; call off the main thread.
    static func read(_ account: AgentAccount) -> Result<RateLimits, Problem> {
        if account.kind == .agy {
            guard AgyCLI.executable() != nil else { return .failure(.notInstalled) }
            guard let limits = AgyCLI.usageLimits() else { return .failure(.noAnswer) }
            return .success(limits)
        }
        let path = InstalledAgents.loginPATH() ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let executable = SignInCheck.executable(account.kind.rawValue, path: path) else { return .failure(.notInstalled) }
        let environment = Self.environment(account, path: path)
        return account.kind == .claude ? claude(executable, environment: environment) : codex(executable, environment: environment)
    }

    /// What the CLI runs with: the login shell's PATH (some installs are scripts that look for
    /// node), the account's own folder or none at all, and no Tako session's identity.
    static func environment(_ account: AgentAccount, path: String) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("HT_") || $0.key == "HT_HOME" }
        environment["PATH"] = path
        if let variable = account.kind.adapter?.homeVariable, !variable.isEmpty { environment[variable] = nil }
        return environment.merging(account.environment) { _, new in new }
    }

    // MARK: - Claude

    static func claude(_ executable: String, environment: [String: String]) -> Result<RateLimits, Problem> {
        guard let version = runProcess(executable, ["--version"], timeout: 15, environment: environment) else { return .failure(.noAnswer) }
        guard reportsUsage(version: version) else { return .failure(.tooOld) }
        // Safe mode: none of the user's hooks, plugins or MCP servers start for a question like this.
        let arguments = ["--safe-mode", "--no-session-persistence", "--max-turns", "1", "--output-format", "stream-json", "--verbose", "-p", "/usage"]
        guard let output = runProcess(executable, arguments, timeout: 45, environment: environment) else { return .failure(.noAnswer) }
        return claudeLimits(from: output)
    }

    /// "2.1.355 (Claude Code)".
    static func reportsUsage(version: String) -> Bool {
        let parts = version.split(separator: " ").first?.split(separator: ".").compactMap { Int($0) } ?? []
        return parts.count == 3 && !parts.lexicographicallyPrecedes([2, 1, 273])
    }

    /// The `usage_report` on the message that carries `/usage`'s result.
    static func claudeLimits(from output: String) -> Result<RateLimits, Problem> {
        let messages = output.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        guard !messages.isEmpty else { return .failure(.noAnswer) }
        let report = messages.lazy.compactMap { $0["usage_report"] as? [String: Any] }.first
        guard let rows = (report?["rate_limits"] as? [String: Any])?["limits"] as? [[String: Any]] else { return .failure(.noPlanLimits) }
        var limits = RateLimits()
        var scoped: [ScopedLimit] = []
        for row in rows {
            guard let kind = row["kind"] as? String, let percent = row["percent"] as? Double else { continue }
            let resets = (row["resets_at"] as? String).flatMap(LimitStop.timestamp)
            switch kind {
            case "session": (limits.fiveHourPercent, limits.fiveHourResets) = (percent, resets)
            case "weekly_all": (limits.sevenDayPercent, limits.sevenDayResets) = (percent, resets)
            default:
                scoped.append(ScopedLimit(name: scopeName(row) ?? kind.replacingOccurrences(of: "_", with: " "),
                                          isWeekly: row["group"] as? String != "session", percent: percent, resets: resets))
            }
        }
        limits.scoped = scoped
        return limits.fiveHourPercent == nil && limits.sevenDayPercent == nil && scoped.isEmpty ? .failure(.noPlanLimits) : .success(limits)
    }

    private static func scopeName(_ row: [String: Any]) -> String? {
        let scope = row["scope"] as? [String: Any]
        return ["model", "surface"].lazy.compactMap { (scope?[$0] as? [String: Any])?["display_name"] as? String }.first
    }

    // MARK: - Codex

    static func codex(_ executable: String, environment: [String: String], timeout: TimeInterval = 30) -> Result<RateLimits, Problem> {
        askCodex(executable, environment: environment, "account/rateLimits/read", timeout: timeout).map(codexLimits) ?? .failure(.noAnswer)
    }

    /// One question to Codex's app-server over stdio: its whole answer, or nil when none came.
    static func askCodex(_ executable: String, environment: [String: String], _ method: String, params: [String: Any]? = nil,
                         timeout: TimeInterval = 30) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"]
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let writer = input.fileHandleForWriting
        // A Codex that quits at once must not take the app down with it.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        defer {
            try? writer.close()
            if process.isRunning { process.terminate() }
        }
        func send(_ message: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
            try? writer.write(contentsOf: data + Data("\n".utf8))
        }
        let lines = LineReader(output.fileHandleForReading, until: Date().addingTimeInterval(timeout))
        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "tako", "title": "Tako", "version": "1"]]])
        guard let hello = answer(1, in: lines), hello["error"] == nil else { return nil }
        send(["method": "initialized"])
        var question: [String: Any] = ["id": 2, "method": method]
        if let params { question["params"] = params }
        send(question)
        return answer(2, in: lines)
    }

    private static func answer(_ id: Int, in lines: LineReader) -> [String: Any]? {
        while let line = lines.next() {
            // Notifications come in between.
            if let json = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], json["id"] as? Int == id, json["method"] == nil { return json }
        }
        return nil
    }

    /// Codex's own windows, and those of any model metered apart.
    static func codexLimits(from answer: [String: Any]) -> Result<RateLimits, Problem> {
        guard let result = answer["result"] as? [String: Any] else {
            let message = (answer["error"] as? [String: Any])?["message"] as? String ?? ""
            return .failure(message.contains("authentication required") ? .noPlanLimits : .noAnswer)
        }
        guard var limits = (result["rateLimits"] as? [String: Any]).flatMap(CodexUsage.limits(fromSnapshot:)) else { return .failure(.noPlanLimits) }
        let others = (result["rateLimitsByLimitId"] as? [String: [String: Any]] ?? [:]).filter { $0.key != "codex" }
        limits.scoped = others.sorted { $0.key < $1.key }.flatMap { id, snapshot in
            CodexUsage.scoped(snapshot, name: snapshot["limitName"] as? String ?? id)
        }
        return .success(limits)
    }

    /// Lines from a pipe until a deadline: a child that keeps the pipe open can't hold the caller.
    private final class LineReader {
        private let handle: FileHandle
        private let deadline: Date
        private var buffer = Data()

        init(_ handle: FileHandle, until deadline: Date) {
            self.handle = handle
            self.deadline = deadline
        }

        func next() -> Data? {
            while true {
                if let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = Data(buffer[buffer.startIndex..<end])
                    buffer = Data(buffer[buffer.index(after: end)...])
                    return line
                }
                let left = deadline.timeIntervalSinceNow
                var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard left > 0, poll(&descriptor, 1, Int32(left * 1000) + 1) > 0 else { return nil }
                var chunk = [UInt8](repeating: 0, count: 65536)
                let count = Darwin.read(handle.fileDescriptor, &chunk, chunk.count)
                guard count > 0 else { return nil }
                buffer.append(contentsOf: chunk[0..<count])
            }
        }
    }
}
