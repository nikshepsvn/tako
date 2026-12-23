import Foundation

/// Lets agents started together share a box's setup: the first does the whole of it, the others
/// wait for that and then run the light script, which only has their own part to do. A setup that
/// failed before the box was ready has failed for all of them, so they say so together instead of
/// trying one after the other.
actor SetupGate {
    typealias Work = @Sendable () async throws -> BoxCommandResult

    /// The setup each box is known to have, as `BoxBootstrap.stamp`.
    private var ready: [String: String] = [:]
    private var leading: [String: Task<Outcome, Never>] = [:]

    private enum Outcome {
        case ready
        /// It failed for everyone who waits.
        case failed(Error)
        /// The leader's pane was closed before anything was sent: the next one leads.
        case abandoned
    }

    /// `known`: the box has been set up before, so the light script is worth a try first. Returns
    /// the result as the box gave it, also when the agent's own part failed.
    func run(box: String, stamp: String, known: Bool, light: @escaping Work, full: @escaping Work) async throws -> BoxCommandResult {
        // Twice at most: a box that keeps saying it isn't ready gets the whole setup from each.
        for _ in 0..<2 {
            while let leader = leading[box] {
                if case .failed(let failure) = await leader.value { throw failure }
            }
            guard ready[box] == stamp else { return try await lead(box, stamp, known ? Self.lightFirst(light, full) : full) }
            let result = try await light()
            if result.exitCode != BoxBootstrap.notReady { return result }
            if ready[box] == stamp, leading[box] == nil { ready[box] = nil }
        }
        return try await lead(box, stamp, full)
    }

    /// The box's own part, while the agents' are still being got ready: the first to come does it, the
    /// others wait for it. Nil for those, and for a box that has it.
    func ahead(box: String, stamp: String, _ work: @escaping Work) async throws -> BoxCommandResult? {
        while let leader = leading[box] {
            if case .failed(let failure) = await leader.value { throw failure }
        }
        return ready[box] == stamp ? nil : try await lead(box, stamp, work)
    }

    /// Its own task: the pane that leads may be closed while the others still wait. It takes itself
    /// off the list before it ends, so nobody who waited finds it there again.
    private func lead(_ box: String, _ stamp: String, _ work: @escaping Work) async throws -> BoxCommandResult {
        let task = Task { try await work() }
        leading[box] = Task {
            let outcome = await Self.outcome(task)
            if case .ready = outcome { ready[box] = stamp } else { ready[box] = nil }
            leading[box] = nil
            return outcome
        }
        return try await task.value
    }

    /// What went wrong before the box was ready; an agent's own trouble after that is its own.
    private static func outcome(_ task: Task<BoxCommandResult, Error>) async -> Outcome {
        do {
            let result = try await task.value
            if BoxBootstrap.said("box-ready", in: result.stdout) { return .ready }
            _ = try BoxSetup.checked(result)
            return .ready
        } catch is StartAbandoned { return .abandoned } catch { return .failed(error) }
    }

    private static func lightFirst(_ light: @escaping Work, _ full: @escaping Work) -> Work {
        {
            let result = try await light()
            return result.exitCode == BoxBootstrap.notReady ? try await full() : result
        }
    }
}
