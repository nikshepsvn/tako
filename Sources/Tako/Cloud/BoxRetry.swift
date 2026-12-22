import Foundation

/// Repeats a request while boat says "ask again shortly", for at most `limit` seconds of waiting.
/// Limits, refusals and anything else final are thrown at once: retrying into a limit only makes
/// it worse. Only for requests that are safe to send twice.
struct BoxRetry: Sendable {
    /// A lost connection may be a second of bad Wi-Fi, but offline is offline.
    static let transportTries = 3

    var limit: Double = 90
    var pause: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    func callAsFunction<T>(_ work: () async throws -> T) async throws -> T {
        var waited = 0.0
        var step = 1.0
        var dropped = 0
        while true {
            do {
                return try await work()
            } catch let error as BoxError {
                var wait = step
                switch error {
                case .transport:
                    dropped += 1
                    guard dropped < Self.transportTries else { throw error }
                case .temporary(_, _, let after?): wait = max(1, Double(after))
                default: guard error.isTemporary else { throw error }
                }
                guard waited + wait <= limit, !Task.isCancelled else { throw error }
                await pause(wait)
                waited += wait
                step = min(step * 2, 15)
            }
        }
    }
}
