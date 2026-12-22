import CCef
import Foundation

/// Drives CEF's message loop from the main run loop (external message pump).
///
/// CEF requests work via `on_schedule_message_pump_work(delay_ms)`; we honor
/// those requests with one-shot timers clamped to the poll interval, and
/// additionally run a steady fallback poll so work is never starved (the
/// official cefclient pattern). The poll is needed because CEF's external
/// pump does not re-request delayed work that was posted while it was already
/// running, so a delayed task is only picked up by the next poll.
///
/// Tako patch: the poll runs at ~30 Hz while browsers exist, and drops to a
/// slow, coalescable tick when the runtime is idle (no browsers), so a
/// Chromium that stays alive with no pages costs ~1 wakeup/s instead of 30.
/// All work happens on the main thread, with a re-entrancy guard around
/// `cef_do_message_loop_work()`.
@MainActor
final class CefMessagePump {
    /// Poll interval while browsers exist (33 ms ≈ 30 Hz).
    static let activeInterval: TimeInterval = 0.033
    /// Poll interval while idle: bounds how late a stranded delayed task runs
    /// when nothing is on screen.
    static let idleInterval: TimeInterval = 1.0
    /// CEF ends a slice of work after 10 ms.
    static let fullSlice: TimeInterval = 0.009
    /// Tako patch: how many polls apart CEF's queue is probed (about 8 a second).
    static let pollsPerProbe = 4

    private var fallbackTimer: Timer?
    private var scheduledTimer: Timer?
    private var isPerformingWork = false
    private var isContinuing = false
    private var polls = 0
    /// Probes' worth of time the one in CEF's queue has waited; nil when none is in it.
    private var probesWaited: Int?
    /// Told at every probe how long the last one has waited so far, 0 once it had its turn.
    var onProbe: (@MainActor (TimeInterval) -> Void)?
    private var isRunning = false
    /// Whether the slow idle poll is in effect.
    private(set) var isIdle = false

    private var pollInterval: TimeInterval { isIdle ? Self.idleInterval : Self.activeInterval }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        startFallbackTimer()
    }

    func stop() {
        isRunning = false
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        scheduledTimer?.invalidate()
        scheduledTimer = nil
    }

    /// Switches between the 30 Hz and the idle poll. Going active also does a
    /// slice of work right away so nothing waits out the idle tick.
    func setIdle(_ idle: Bool) {
        guard idle != isIdle else { return }
        isIdle = idle
        guard isRunning else { return }
        startFallbackTimer()
        if !idle { performWork() }
    }

    private func startFallbackTimer() {
        fallbackTimer?.invalidate()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { _ in
            // Timer fires on the main run loop; CEF's UI thread is the main
            // thread with an external pump.
            MainActor.assumeIsolated {
                CefRuntime.shared.messagePump?.poll()
            }
        }
        // Idle ticks may be coalesced with other wakeups by the OS.
        if isIdle { timer.tolerance = Self.idleInterval * 0.2 }
        // .common so the pump keeps running during window drags/menus.
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    /// Entry point for `on_schedule_message_pump_work`. May be called from
    /// any thread.
    nonisolated func scheduleWork(delayMilliseconds: Int64) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.scheduleOnMain(delayMilliseconds: delayMilliseconds)
            }
        }
    }

    private func scheduleOnMain(delayMilliseconds: Int64) {
        guard isRunning else { return }
        scheduledTimer?.invalidate()
        scheduledTimer = nil
        if delayMilliseconds <= 0 {
            performWork()
            return
        }
        let delay = min(TimeInterval(delayMilliseconds) / 1000.0, pollInterval)
        let timer = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated {
                CefRuntime.shared.messagePump?.performWork()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        scheduledTimer = timer
    }

    private func poll() {
        performWork()
        guard let onProbe, !isIdle else { return }
        polls += 1
        guard polls % Self.pollsPerProbe == 0 else { return }
        // Counted in polls, not by the clock: time the app itself kept the main thread doesn't count.
        if let waited = probesWaited {
            probesWaited = waited + 1
            return onProbe(TimeInterval(waited + 1) * TimeInterval(Self.pollsPerProbe) * Self.activeInterval)
        }
        onProbe(0)
        probesWaited = 0
        let task = cefAllocate(cef_task_t.self, owner: self)
        task.pointee.execute = { taskSelf in
            let pump = cefOwner(CefMessagePump.self, taskSelf.map(UnsafeMutableRawPointer.init))
            MainActor.assumeIsolated { pump?.probesWaited = nil }
        }
        if cef_post_task(TID_UI, task) == 0 { probesWaited = nil }
    }

    func performWork() {
        guard isRunning, !isPerformingWork else { return }
        isPerformingWork = true
        let start = ProcessInfo.processInfo.systemUptime
        cef_do_message_loop_work()
        isPerformingWork = false
        // Tako patch: a slice that ran its full time left work behind, and CEF
        // doesn't say so. Go on once the app has had its turn, not a poll later.
        guard ProcessInfo.processInfo.systemUptime - start >= Self.fullSlice, !isContinuing else { return }
        isContinuing = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.isContinuing = false
                self.performWork()
            }
        }
    }
}
