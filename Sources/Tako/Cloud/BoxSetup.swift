import Foundation

/// Runs the setup script on a box to its end, however long the clone takes. The script is safe to
/// send twice (one lock, every step checks first), so a lost answer is simply asked again.
struct BoxSetup {
    /// Longer than the script waits for another agent's setup, so its own message comes first.
    static let longest = 3600.0

    var provider: BoxProvider
    var boxID: String
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    var limit = BoxSetup.longest
    /// What the script says it is busy with, while it runs.
    var onStep: @Sendable (String) -> Void = { _ in }

    /// `isSetUp`: the box has its clone, so what is left takes seconds and fits one request.
    func run(_ script: String, env: [String: String], stdin: String, isSetUp: Bool) async throws -> BoxCommandResult {
        try Self.checked(try await answer(script, env: env, stdin: stdin, isSetUp: isSetUp))
    }

    /// The script's result, also when it failed.
    func answer(_ script: String, env: [String: String], stdin: String, isSetUp: Bool) async throws -> BoxCommandResult {
        let retry = BoxRetry(pause: pause)
        if isSetUp {
            return try await retry { try await provider.run(boxID, command: script, env: env, stdin: stdin, timeoutSeconds: 600) }
        }
        let process = try await retry { try await provider.start(boxID, command: script, env: env, stdin: stdin) }
        return try await finish(process, retry: retry)
    }

    static func checked(_ result: BoxCommandResult) throws -> BoxCommandResult {
        guard result.succeeded else {
            let said = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BoxError.command("preparing the box failed" + (result.timedOut ? " (timed out)" : "") + ": " + String(said.suffix(300)))
        }
        return result
    }

    private func finish(_ process: Int, retry: BoxRetry) async throws -> BoxCommandResult {
        var waited = 0.0
        while true {
            switch try await retry({ try await provider.status(boxID, process: process) }) {
            case .done(let result): return result
            case .running(let said): BoxBootstrap.step(in: said).map(onStep)
            }
            guard waited < limit else {
                try? await provider.cancel(boxID, process: process)
                throw BoxError.timedOut("the box to be set up (\(Int(limit / 60)) minutes). Tako stopped the setup")
            }
            // Most of it is over in seconds, and a clone that isn't can wait for the next look.
            let wait = waited < 5 ? 0.5 : waited < 30 ? 1.0 : 3.0
            await pause(wait)
            waited += wait
        }
    }
}
