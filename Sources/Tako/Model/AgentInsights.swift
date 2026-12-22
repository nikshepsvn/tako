import Foundation

/// One line in an agent's activity history, built from hooks. Powers the timeline and the
/// "since you left" recap.
struct TimelineEvent: Identifiable, Equatable {
    enum Kind: String { case prompt, tool, edit, approval, test, done, failure, message, note }
    let id = UUID()
    let date: Date
    let kind: Kind
    let text: String
}

/// Claude statusLine telemetry for one session.
struct UsageSnapshot: Equatable {
    var costUSD: Double?
    var contextPercent: Double?
    /// How much of the window that is, in tokens.
    var contextTokens: Int?
    var model: String?
    /// The model's id ("claude-opus-5-5"), which a relaunch can be given.
    var modelID: String?
    /// The effort it runs at, where its CLI says.
    var effort: ReasoningEffort?
    var limits: RateLimits?

    /// A CLI named the model it runs on (its id, without a title). What was known of another
    /// model's effort goes with it; a report without one leaves the same model's alone.
    mutating func runs(on id: String, effort: ReasoningEffort? = nil) {
        if modelID != id { (model, self.effort) = (nil, nil) }
        modelID = id
        if let effort { self.effort = effort }
    }
}

/// A limit on part of an account: one model's week, or one of agy's model groups.
struct ScopedLimit: Equatable, Codable {
    var name: String
    /// Else the 5-hour window.
    var isWeekly: Bool
    var percent: Double
    var resets: Date?
    var readAt: Date?
}

/// Account-wide rate-limit windows (shared by every agent on the account).
struct RateLimits: Equatable, Codable {
    var fiveHourPercent: Double?
    var fiveHourResets: Date?
    var sevenDayPercent: Double?
    var sevenDayResets: Date?
    /// When the account said so. Nil in readings saved before Tako kept it.
    var readAt: Date?
    /// Limits on one model or group. Nil when the source doesn't say (an agent's status line),
    /// empty when the account has none.
    var scoped: [ScopedLimit]?

    /// Whether these are the same numbers, whenever they were read.
    func matches(_ other: RateLimits?) -> Bool { undated == other?.undated }

    private var undated: RateLimits {
        var limits = self
        limits.readAt = nil
        for index in (limits.scoped ?? []).indices { limits.scoped?[index].readAt = nil }
        return limits
    }

    /// Worth showing over `known`: other numbers, or the same ones a minute or more later (an
    /// agent's status line repeats them several times a second).
    func isNews(over known: RateLimits?) -> Bool {
        guard matches(known) else { return true }
        guard let readAt else { return false }
        return known?.readAt.map { readAt.timeIntervalSince($0) >= 60 } ?? true
    }

    func read(at date: Date) -> RateLimits {
        var limits = self
        limits.readAt = date
        for index in (limits.scoped ?? []).indices where limits.scoped?[index].readAt == nil { limits.scoped?[index].readAt = date }
        return limits
    }

    /// This reading, with windows it says nothing about kept from `known`: Codex sends only what
    /// changed.
    func filling(from known: RateLimits?) -> RateLimits {
        guard let known else { return self }
        var limits = self
        if fiveHourPercent == nil { limits.fiveHourPercent = known.fiveHourPercent; limits.fiveHourResets = known.fiveHourResets }
        if sevenDayPercent == nil { limits.sevenDayPercent = known.sevenDayPercent; limits.sevenDayResets = known.sevenDayResets }
        return limits
    }

    /// "read 3 h ago". A percentage without its age is worse than none.
    func age(now: Date = Date()) -> String {
        guard let readAt else { return "age unknown" }
        let seconds = max(0, now.timeIntervalSince(readAt))
        switch seconds {
        case ..<60: return "read just now"
        case ..<3600: return "read \(Int(seconds / 60)) min ago"
        case ..<86400: return "read \(Int(seconds / 3600)) h ago"
        default: return "read \(Int(seconds / 86400)) d ago"
        }
    }

    /// "5h 12% · week 40% · read 2 min ago". A window that has reset since says so, not 0%:
    /// what was used after the reset, nobody has read.
    func summary(now: Date = Date()) -> String {
        func window(_ name: String, _ percent: Double?, _ reset: Date?) -> String? {
            percent.map { reset.map { $0 <= now } == true ? "\(name) reset since" : "\(name) \(Int($0))%" }
        }
        return [window("5h", fiveHourPercent, fiveHourResets), window("week", sevenDayPercent, sevenDayResets), age(now: now)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Too old to plan by, so drawn dimmer.
    func isStale(now: Date = Date()) -> Bool { readAt.map { now.timeIntervalSince($0) > 15 * 60 } ?? true }

    var highest: Double { max(fiveHourPercent ?? 0, sevenDayPercent ?? 0) }

    /// A saved reading as of `now`: a window that has reset since is back to zero.
    func current(at now: Date = Date()) -> RateLimits {
        var limits = self
        if let reset = fiveHourResets, reset <= now { limits.fiveHourPercent = 0; limits.fiveHourResets = nil }
        if let reset = sevenDayResets, reset <= now { limits.sevenDayPercent = 0; limits.sevenDayResets = nil }
        return limits
    }
}

/// Claude's own todo list, from TaskCreated/TaskCompleted hooks.
struct TaskProgress: Equatable {
    var subjects: [String: String] = [:]
    var completed: Set<String> = []
    var order: [String] = []

    var total: Int { order.count }
    var done: Int { completed.count }
    var current: String? { order.first { !completed.contains($0) }.flatMap { subjects[$0] } }
}

/// A Claude subagent still running, from SubagentStart; SubagentStop removes it.
struct Subagent: Equatable {
    /// "Explore", "general-purpose", or a custom agent's name.
    var type: String
    var startedAt: Date
}

/// The last test run an agent did, from PostToolUse / PostToolUseFailure on test commands.
struct TestEvidence: Equatable {
    var passed: Bool
    var summary: String
    var date: Date
}

/// Size of an agent's uncommitted plus branch changes.
struct DiffStat: Equatable {
    var added: Int
    var removed: Int
    var files: Int

    var isEmpty: Bool { files == 0 }
    var text: String { "+\(added) −\(removed) · \(files) file\(files == 1 ? "" : "s")" }
}

enum PromptAnswer: String { case approve, always, deny }

/// A PermissionRequest hook held open until someone decides.
struct PendingApproval {
    let id = UUID()
    let source: String
    let toolName: String
    let summary: String
    /// The whole request (full command, absolute path), which Sumi's guard checks.
    var request = ""
    /// Set when the agent didn't say what it asks to run or which file to change.
    var unnamed: String?
    let suggestions: Any?
    let createdAt = Date()
    let reply: ControlServer.Reply
}

enum TestCommand {
    /// Programs that are test runners by themselves.
    private static let runners: Set<String> = ["pytest", "py.test", "jest", "vitest", "mocha", "phpunit", "rspec", "unittest", "ctest"]
    /// Tools whose `test` subcommand runs the tests.
    private static let testSubcommand: Set<String> = ["go", "cargo", "swift", "npm", "pnpm", "yarn", "bun", "make",
                                                      "gradle", "gradlew", "mvn", "mvnw", "dotnet", "deno", "mix", "rails",
                                                      "rake", "flutter", "dart", "bazel", "playwright", "manage.py"]
    /// Tools that start another program: `npx vitest`, `pnpm jest`, `python -m pytest`, `bundle exec rspec`.
    private static let launchers: Set<String> = ["npx", "pnpx", "bunx", "npm", "pnpm", "yarn", "bun", "python", "python3", "bundle", "uv", "poetry"]
    /// Flags (lowercased) whose value is the next word: `make -C dir test`, `pnpm --filter x test`.
    private static let valueFlags: Set<String> = ["-c", "-f", "--filter", "--prefix", "--cwd", "--dir", "-w", "--workspace"]

    /// Whether any command in a shell line runs tests. Matches runner programs, not the word
    /// "test" anywhere: `ls tests/`, `grep test` and `git commit -m "add tests"` aren't test runs.
    static func matches(_ command: String) -> Bool {
        segments(command.lowercased()).contains(where: runsTests)
    }

    private static func runsTests(_ segment: [String]) -> Bool {
        // Past `FOO=1`, `sudo`, `env`, `time` and `timeout 600`; `./node_modules/.bin/jest` is `jest`.
        var words = segment.drop {
            $0.contains("=") || $0.first?.isNumber == true
                || ["sudo", "env", "time", "command", "timeout", "nice", "nohup"].contains($0)
        }
        guard let first = words.popFirst() else { return false }
        let program = (first as NSString).lastPathComponent
        // `bash -c "npm test"`: the quoted command is one word.
        if ["bash", "sh", "zsh"].contains(program), words.first == "-c", let script = words.dropFirst().first {
            return matches(script)
        }
        if runners.contains(program) { return true }
        if program == "xcodebuild", words.contains(where: { $0 == "test" || $0 == "test-without-building" }) { return true }
        // Past flags before the subcommand: `pnpm -r test`, `make -C dir test`, `yarn workspace a test`.
        while let word = words.first, word.hasPrefix("-") || (program == "yarn" && word == "workspace") {
            words = words.dropFirst()
            if valueFlags.contains(word) || word == "workspace" { words = words.dropFirst() }
        }
        let next = words.first ?? ""
        if testSubcommand.contains(program), next == "test" || next.hasPrefix("test:") { return true }
        if program == "npm", next == "t" { return true }
        if ["npm", "pnpm", "yarn", "bun"].contains(program), next == "run", words.dropFirst().first?.hasPrefix("test") == true { return true }
        if program == "cargo", next == "nextest" { return true }
        // `npx playwright test`, `python -m unittest`, `python manage.py test`, `bundle exec rake test`.
        if launchers.contains(program) {
            if ["exec", "x", "dlx", "run"].contains(next) { words = words.dropFirst() }
            return runsTests(Array(words))
        }
        return false
    }

    /// The words of each command in a shell line, split at `;`, `&&`, `||`, `|`, `&` and newlines
    /// outside quotes. Quotes are dropped; parentheses and braces around a subshell too.
    private static func segments(_ line: String) -> [[String]] {
        var result: [[String]] = [], words: [String] = [], word = ""
        var quote: Character?
        func endWord() { if !word.isEmpty { words.append(word); word = "" } }
        func endSegment() { endWord(); if !words.isEmpty { result.append(words); words = [] } }
        for character in line {
            if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ";" || character == "&" || character == "|" || character == "\n" {
                endSegment()
            } else if character.isWhitespace || "(){}".contains(character) {
                endWord()
            } else {
                word.append(character)
            }
        }
        endSegment()
        return result
    }

    /// "48 passed", "3 failed, 45 passed", "Tests: 2 failed" — the line a human would look for.
    static func summary(from output: String, passed: Bool) -> String {
        let keywords = ["passed", "failed", "failing", "passing", "tests", "error"]
        // From the end, where it usually is, and no further than it takes.
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            let lowered = line.lowercased()
            guard keywords.contains(where: { lowered.contains($0) }) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.count < 140 { return trimmed }
        }
        return passed ? "tests passed" : "tests failed"
    }
}
