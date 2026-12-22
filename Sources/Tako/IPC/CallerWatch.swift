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
    /// By call, then by what is held: one close_terminal can wait on a question per terminal.
    private static var undo: [String: [UUID: () -> Void]] = [:]
    /// The latest callers to leave. A call may get to its question, or to its next one, only after
    /// that (it looks things up off the main thread first), and must find out then.
    private static var gone: [String] = []

    /// Runs `action` if the caller of `call` hangs up before `finished`, or at once if it has.
    static func ifCallerLeaves(_ call: String?, id: UUID = UUID(), _ action: @escaping () -> Void) {
        guard let call else { return }
        if gone.contains(call) { return action() }
        undo[call, default: [:]][id] = action
    }

    /// `id` alone is over, or without one everything held for `call`.
    static func finished(_ call: String?, id: UUID? = nil) {
        guard let call else { return }
        guard let id else { undo[call] = nil; return }
        undo[call]?[id] = nil
        if undo[call]?.isEmpty == true { undo[call] = nil }
    }

    static func callerLeft(_ call: String) {
        gone.append(call)
        if gone.count > 100 { gone.removeFirst() }
        for action in (undo.removeValue(forKey: call) ?? [:]).values { action() }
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
