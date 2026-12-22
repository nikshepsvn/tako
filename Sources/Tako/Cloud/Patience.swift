import Foundation

/// Waiting for the user's answer, but not for ever: a box may be running meanwhile.
@MainActor
enum Patience {
    @MainActor
    private final class Once<Value: Sendable> {
        var waiting: CheckedContinuation<Value?, Never>?
        func end(_ value: Value?) { waiting?.resume(returning: value); waiting = nil }
    }

    /// What `answer` gives, or nil when `wait` was over first. The question stays open.
    static func value<Value: Sendable>(of answer: Task<Value, Never>, orAfter wait: @escaping @Sendable () async -> Void) async -> Value? {
        let once = Once<Value>()
        return await withCheckedContinuation { continuation in
            once.waiting = continuation
            Task { @MainActor in once.end(await answer.value) }
            Task { @MainActor in await wait(); once.end(nil) }
        }
    }
}
