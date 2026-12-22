import Foundation

/// For scripts/climb only: writes how long the main thread stays busy without returning to its
/// run loop, one "start_us duration_us" line per stretch (start: microseconds since 1970), to the
/// file named by TAKO_MAIN_PROBE. A key press or click waits at most that long. Without the
/// variable nothing is installed.
enum MainThreadProbe {
    nonisolated(unsafe) private static var log: RotatingLog?
    /// Main thread only, as is `lines`.
    nonisolated(unsafe) private static var busySince: UInt64?
    nonisolated(unsafe) private static var lines: [String] = []
    nonisolated(unsafe) private static var flushedAt: UInt64 = 0
    /// Shorter stretches are left out: no one can notice them, and they are most of the lines.
    private static let shortest: UInt64 = 500

    static func installIfAsked() {
        guard let path = ProcessInfo.processInfo.environment["TAKO_MAIN_PROBE"], !path.isEmpty else { return }
        log = RotatingLog(url: URL(fileURLWithPath: path), maxBytes: 100_000_000, keep: 0)
        busySince = now()
        // The loop's own bookkeeping comes first and its last observers (Core Animation's commit
        // is one) come before ours, so their work counts as busy time.
        observe([.afterWaiting, .beforeTimers], order: Int.min)
        observe([.beforeWaiting], order: Int.max)
    }

    private static func observe(_ activities: CFRunLoopActivity, order: Int) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, order) { _, activity in
            let time = now()
            if let since = busySince, activity != .afterWaiting { close(since, time) }
            busySince = activity == .beforeWaiting ? nil : time
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func close(_ since: UInt64, _ time: UInt64) {
        if time > since, time - since >= shortest { lines.append("\(since) \(time - since)") }
        guard !lines.isEmpty, time > flushedAt + 1_000_000 else { return }
        flushedAt = time
        log?.append(lines.joined(separator: "\n"))
        lines.removeAll(keepingCapacity: true)
    }

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_REALTIME) / 1000 }
}
