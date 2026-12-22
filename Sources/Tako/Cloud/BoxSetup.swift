import Foundation

/// Runs the setup script on a box to its end, however long the clone takes. The script is safe to
/// send twice (one lock, every step checks first), so a lost answer is simply asked again.
struct BoxSetup {
    /// Longer than the script waits for another agent's setup, so its own message comes first.
    static let limit = 3600.0

    var provider: BoxProvider
    var boxID: String
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    /// `isSetUp`: the box has its clone, so what is left takes seconds and fits one request.
    func run(_ script: String, env: [String: String], stdin: String, isSetUp: Bool) async throws -> BoxCommandResult {
        let retry = BoxRetry(pause: pause)
        let result: BoxCommandResult
        if isSetUp {
            result = try await retry { try await provider.run(boxID, command: script, env: env, stdin: stdin, timeoutSeconds: 600) }
        } else {
            let process = try await retry { try await provider.start(boxID, command: script, env: env, stdin: stdin) }
            result = try await finish(process, retry: retry)
        }
        guard result.succeeded else {
            let said = (result.stderr + result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BoxError.command("preparing the box failed" + (result.timedOut ? " (timed out)" : "") + ": " + String(said.suffix(300)))
        }
        return result
    }

    private func finish(_ process: Int, retry: BoxRetry) async throws -> BoxCommandResult {
        var waited = 0.0
        while true {
            if let result = try await retry({ try await provider.result(boxID, process: process) }) { return result }
            guard waited < Self.limit else {
                try? await provider.cancel(boxID, process: process)
                throw BoxError.timedOut("the box to be set up (\(Int(Self.limit / 60)) minutes). Tako stopped the setup")
            }
            let wait = waited < 30 ? 1.0 : 3.0
            await pause(wait)
            waited += wait
        }
    }
}
