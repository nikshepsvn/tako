import Foundation

/// Whether another Tako already owns the control socket.
enum RunningInstance: Equatable {
    /// Nothing listens there: this copy may.
    case none
    /// It answered, whatever it said.
    case answering
    /// It took the connection and never answered. Busy or stuck, its agents may still be running.
    case silent

    /// Asks, waiting `timeout` seconds in all for an answer. A connection dropped sooner is
    /// asked again: a Tako that is quitting drops it, and is gone a moment later.
    static func probe(socketPath: String = ControlPaths.socketPath, timeout: Int = 3) -> RunningInstance {
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        while true {
            do {
                let left = max(1, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                _ = try sendControlRequest(ControlRequest(cmd: .list), socketPath: socketPath, timeout: left)
                return .answering
            } catch SocketClientError.connectFailed {
                return .none
            } catch SocketClientError.badResponse {
                return .answering
            } catch {
                // Nothing came back, or the request couldn't be written.
                guard Date() < deadline else { return .silent }
                usleep(200_000)
            }
        }
    }
}
