import Foundation

/// Whether the ports last seen for a terminal are those of the process it runs now. After a
/// restart a look at the processes can still find the old one on its way out, and its ports would
/// pass for the new one's. They count once a look that began after the old process had gone is in.
struct PortsSeen {
    private var restarts = 0
    /// Nil while the process the last restart ended may still run.
    private var goneAt: Date? = .distantPast
    private var lookedAt = Date.distantPast

    /// Returns this restart's number, for `oldProcessGone`.
    mutating func restarted() -> Int {
        restarts += 1
        goneAt = nil
        return restarts
    }

    /// Ignored when it was restarted again since: another process is on its way out now.
    mutating func oldProcessGone(restart: Int, at time: Date) {
        if restart == restarts { goneAt = time }
    }

    mutating func looked(at time: Date) { lookedAt = time }

    var areCurrent: Bool { goneAt.map { lookedAt >= $0 } ?? false }
}
