import Foundation

/// How a tool call may run beside the agent's others.
enum MCPToolLane {
    /// Only looks, or holds its call open (a wait, the user's approval, a page or server coming
    /// up): runs on its own, so it never keeps another call waiting.
    case alone
    /// Quick and with an effect: one after another, in the order the agent sent them, so two
    /// messages can't swap.
    case ordered
}

/// Tools with an effect whose reply can take a while. The rest of what isn't read-only is ordered.
private let holdingTools: Set<String> = [
    "start_agent", "start_server", "restart_server", "stop_server", "open_in_browser",
    "close_terminal", "restart_agent", "trust_folder", "sign_in", "orphans", "peer", "standup", "reopen_session",
]

func mcpToolLane(_ name: String) -> MCPToolLane {
    readOnlyTools.contains(name) || holdingTools.contains(name) ? .alone : .ordered
}

/// Runs an MCP server's tool calls off its read loop, so pings, cancellations and other calls are
/// read while one waits. A cancelled call hangs up on Tako and is never answered, as MCP asks.
final class MCPCallRunner: @unchecked Sendable {
    /// Does the call and returns its reply; `cancel` is what the call's requests are sent with.
    typealias Work = (_ cancel: ControlRequestCancel) -> [String: Any]?

    private let emit: ([String: Any]) -> Void
    private let lock = NSLock()
    private var open: [String: ControlRequestCancel] = [:]
    private let ordered = DispatchQueue(label: "dev.tako.mcp.ordered")
    /// Calls that were started and are quick to finish, which the end of input waits for.
    private let quick = DispatchGroup()

    init(emit: @escaping ([String: Any]) -> Void) {
        self.emit = emit
    }

    /// Runs `work` for the request `id` in `lane` and returns at once.
    func start(id: Any, lane: MCPToolLane, _ work: @escaping Work) {
        let key = mcpRequestKey(id), cancel = ControlRequestCancel()
        lock.lock()
        open[key] = cancel
        lock.unlock()
        quick.enter()
        let run: @Sendable () -> Void = { [self] in
            defer { quick.leave() }
            let reply = cancel.isCancelled ? nil : work(cancel)
            // Taken out and checked together, so a cancel that arrives now has nothing to stop.
            lock.lock()
            if open[key] === cancel { open[key] = nil }
            lock.unlock()
            if !cancel.isCancelled, let reply { emit(reply) }
        }
        switch lane {
        case .ordered: ordered.async(execute: run)
        case .alone: Thread.detachNewThread(run)
        }
    }

    /// `notifications/cancelled`: false when the call is unknown or already answered.
    @discardableResult
    func cancel(id: Any) -> Bool {
        lock.lock()
        let call = open.removeValue(forKey: mcpRequestKey(id))
        lock.unlock()
        call?.cancel()
        return call != nil
    }

    /// The agent closed its end. Calls it had just sent (a script piping requests in) get a moment
    /// to finish; whatever still waits on the user or another agent then ends with the process.
    func drain(seconds: Double) {
        _ = quick.wait(timeout: .now() + seconds)
    }
}
