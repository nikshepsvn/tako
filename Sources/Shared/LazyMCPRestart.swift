import Darwin
import Foundation

/// When `ht mcp-lazy` may stop one of the user's servers, and what the agent is told once it runs
/// again. A server can hold state (a signed-in page, an open database connection) that a new
/// process doesn't have.
extension LazyMCP {
    /// A server nobody has asked anything for this long can be stopped.
    static let idleLimit: TimeInterval = 600

    /// A server that has answered a tool call may hold state, so it is stopped only when the Mac
    /// is short of memory; idle, macOS compresses it otherwise. One that was only asked for its
    /// lists holds nothing.
    static func mayStop(idleFor idle: TimeInterval, usedByAgent: Bool, memoryShort: Bool) -> Bool {
        idle > idleLimit && (!usedByAgent || memoryShort)
    }

    /// macOS reports memory pressure (2 is a warning, 4 critical).
    static func memoryIsShort() -> Bool {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level >= 2
    }

    enum Loss: Equatable {
        /// Stopped here to free memory.
        case idle(minutes: Int)
        /// It ended on its own.
        case exited
    }

    static func note(_ loss: Loss, server: String) -> String {
        let what: String
        switch loss {
        case .idle(let minutes): what = "was stopped after \(minutes) idle minutes because the Mac was short of memory"
        case .exited: what = "had exited since your last call"
        }
        return "Note from Tako: the \(server) MCP server \(what), and was started again. "
            + "Anything it held before (a signed-in page, an open connection, unsaved work) is gone; set it up again if you need it."
    }

    /// `reply` to a tool call with `note` added: another text item in its result, or the end of
    /// its error's message. Nil when the reply has no place for it.
    static func adding(_ note: String, to reply: [String: Any]) -> [String: Any]? {
        var reply = reply
        if var result = reply["result"] as? [String: Any], let content = result["content"] as? [Any] {
            result["content"] = content + [["type": "text", "text": note]]
            reply["result"] = result
            return reply
        }
        if var error = reply["error"] as? [String: Any], let message = error["message"] as? String {
            error["message"] = message + "\n" + note
            reply["error"] = error
            return reply
        }
        return nil
    }
}
