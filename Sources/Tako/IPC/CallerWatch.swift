import Foundation

/// Notices a caller hanging up on a call Tako still holds open: the agent cancelled the tool, its
/// CLI gave up on it, or it exited. Without this a cancelled start_server left its question on
/// screen, and answering it later started a server nobody was waiting for.
final class CallerWatch: @unchecked Sendable {
    /// Names the call to the code that holds it (`ControlRequest.call`).
    let call = UUID().uuidString
    private let source: DispatchSourceRead

    /// Watches a duplicate of `client`, so the reply can close the original in its own time.
    init?(client: Int32, queue: DispatchQueue) {
        let watched = dup(client)
        guard watched >= 0 else { return nil }
        source = DispatchSource.makeReadSource(fileDescriptor: watched, queue: queue)
        source.setCancelHandler { close(watched) }
        source.setEventHandler { [source, call] in
            var byte: UInt8 = 0
            // Callers send one line and then only listen: readable means they closed their end.
            // Anything else they send is ignored, once, so it can't spin this handler.
            let hungUp = recv(watched, &byte, 1, MSG_PEEK | MSG_DONTWAIT) <= 0
            source.cancel()
            guard hungUp else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { HeldCalls.callerLeft(call) } }
        }
        source.resume()
    }

    func stop() { source.cancel() }
}

/// What to undo when the caller of a held call goes away.
@MainActor
enum HeldCalls {
    private static var undo: [String: () -> Void] = [:]
    /// Callers that left before anything was registered for them.
    private static var gone: Set<String> = []

    /// Runs `action` if the caller of `call` hangs up before `finished(call)`.
    static func ifCallerLeaves(_ call: String?, _ action: @escaping () -> Void) {
        guard let call else { return }
        if gone.remove(call) != nil { return action() }
        undo[call] = action
    }

    static func finished(_ call: String?) {
        guard let call else { return }
        undo[call] = nil
    }

    static func callerLeft(_ call: String) {
        if let action = undo.removeValue(forKey: call) { return action() }
        // Most of these never register anything; only the newest can still be on their way.
        if gone.count > 100 { gone.removeAll() }
        gone.insert(call)
    }
}

/// True for the first taker only, from any thread.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { taken = true }
        return !taken
    }
}
