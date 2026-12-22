import CefSwiftUI
import Foundation

/// What the user reads about a page whose process is gone.
struct BrowserStop: Equatable {
    let title: String
    let detail: String

    static func text(byGuard: Bool) -> BrowserStop {
        byGuard ? BrowserStop(title: "Page stopped", detail: "It, or a page sharing its process, sent more than the browser can take and held up every other page.")
            : BrowserStop(title: "Page crashed", detail: "Its process ended. Other pages aren't affected.")
    }
}

/// Stops a page that sends Chromium more than it can take. All pages' messages (titles, console
/// lines, messages between frames) wait in Tako's process, without a limit: such a page holds up
/// every other one, and Tako's memory grows until Chromium ends itself and Tako with it.
///
/// Two things have to be true: Chromium is falling behind (a task of our own waits too long in its
/// queue, or Tako's memory jumps), and one renderer process sends far more than an ordinary page.
/// Only that process is ended; its page says so and can be reloaded. A page that is merely busy, or a
/// slow Mac, meets one of them at most.
@MainActor
final class FloodGuard {
    static let shared = FloodGuard()

    /// Which renderer to stop, if any. Pure: told of the queue's wait, Tako's memory and the
    /// messages sent so far.
    struct Judge {
        /// How long the queue may keep a task waiting. A page that logs 20,000 lines at once while ten
        /// agents listen takes about a second, and then it is over.
        static let longestWait: TimeInterval = 1.5
        /// How much Tako may grow within `growthWindow`.
        static let mostGrowth: UInt64 = 256 << 20
        static let growthWindow: TimeInterval = 1
        /// Messages a second no ordinary page sends: a page logging 300 lines a frame sends 25,000,
        /// but Chromium keeps up with it, so it never falls behind.
        static let floodRate = 10_000.0
        /// How long Chromium gets to work off what a stopped page left before another may be stopped:
        /// the page it was talking to is busy with that too.
        static let grace: TimeInterval = 5

        private var memory: [(bytes: UInt64, at: TimeInterval)] = []
        private var baseline: (sent: [pid_t: Int32], at: TimeInterval)?
        private var stoppedAt: TimeInterval?

        /// `sent` is read only once there is a sign of trouble.
        mutating func judge(waited: TimeInterval, footprint: UInt64, now: TimeInterval, sent: () -> [pid_t: Int32]) -> pid_t? {
            memory.removeAll { now - $0.at > Self.growthWindow }
            memory.append((footprint, now))
            let lowest = memory.map(\.bytes).min() ?? footprint, growth = footprint - lowest
            guard waited > 0 || growth > Self.mostGrowth / 4 else {
                baseline = nil
                return nil
            }
            if let stoppedAt, now - stoppedAt < Self.grace { return nil }
            let current = sent()
            guard let baseline, now > baseline.at else {
                baseline = (current, now)
                return nil
            }
            guard waited >= Self.longestWait || growth >= Self.mostGrowth else { return nil }
            // The kernel's counters are 32 bits and wrap.
            let rates = current.compactMap { pid, count in baseline.sent[pid].map { (pid: pid, rate: Double(count &- $0) / (now - baseline.at)) } }
            guard let top = rates.max(by: { $0.rate < $1.rate }), top.rate >= Self.floodRate else {
                self.baseline = (current, now)
                return nil
            }
            self.baseline = nil
            stoppedAt = now
            return top.pid
        }
    }

    private var judge = Judge()
    private var stoppedAt: Date?

    /// A page whose process just went away was in the one this stopped.
    var stoppedJustNow: Bool { stoppedAt.map { Date().timeIntervalSince($0) < 10 } ?? false }

    func start() {
        CefRuntime.shared.watchQueue { [self] waited in
            guard let flooder = judge.judge(waited: waited, footprint: ProcessUsage.read(getpid())?.footprint ?? 0,
                                            now: ProcessInfo.processInfo.systemUptime, sent: Self.renderersMessages) else { return }
            stoppedAt = Date()
            kill(flooder, SIGKILL)
        }
    }

    /// Messages sent so far by each of Chromium's renderer processes, which are this app's children.
    private static func renderersMessages() -> [pid_t: Int32] {
        var pids = [pid_t](repeating: 0, count: 1024)
        let returned = Int(proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        // libproc answers in pids on some releases and bytes on others.
        let count = min(returned > pids.count ? returned / MemoryLayout<pid_t>.size : returned, pids.count)
        var sent: [pid_t: Int32] = [:]
        for pid in pids.prefix(max(count, 0)) where pid > 0 {
            var name = [CChar](repeating: 0, count: 64), info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name).hasSuffix("(Renderer)"),
                  proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { continue }
            sent[pid] = info.pti_messages_sent
        }
        return sent
    }
}
