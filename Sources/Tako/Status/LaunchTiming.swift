import AppKit

/// How long each part of launch took, written once per launch to events.jsonl (kind
/// "launch-timing"). Every time counts from the kernel's start time for this process, so loading
/// the binary and its frameworks is included. Fields, in milliseconds:
///
///   main_ms        main.swift began
///   ordered_ms     the main window was ordered in
///   did_finish_ms  applicationDidFinishLaunching returned
///   socket_ms      the control socket answers: it listens and the main thread is free to reply
///   window_ms      the window is visible and its first contents were committed to the screen
///   restore_ms     the saved sessions were recreated
///   terminals_ms   every restored terminal's shell runs
///   restored_ms    every restored agent and server runs its command (its last one began then)
///
/// plus how many `terminals` and `commands` were restored. A step that didn't happen within a
/// minute is left out and `complete` is false.
@MainActor
enum LaunchTiming {
    enum Mark: String, CaseIterable {
        case main = "main_ms", ordered = "ordered_ms", didFinish = "did_finish_ms", socket = "socket_ms"
        case window = "window_ms", restore = "restore_ms", terminals = "terminals_ms", restored = "restored_ms"
    }

    private static var marks: [Mark: Int] = [:]
    private static var counts = (terminals: 0, commands: 0)
    private static var recorded = false
    private static var watch: RestoredTerminalWatch?
    private static let giveUpAfter: TimeInterval = 60

    static func mark(_ mark: Mark) { self.mark(mark, at: Date().timeIntervalSince1970) }

    static func mark(_ mark: Mark, at time: TimeInterval) {
        guard !recorded, marks[mark] == nil, let start = processStart else { return }
        marks[mark] = Int(((time - start) * 1000).rounded())
        if marks.count == Mark.allCases.count { record() }
    }

    /// Call once the window has been ordered in. Before the run loop sleeps, and after Core
    /// Animation's own observer (order 2,000,000) has committed what was drawn, a visible window
    /// has its contents on screen.
    static func watchWindow(_ window: NSWindow?) {
        mark(.ordered)
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { observer, _ in
            MainActor.assumeIsolated {
                if window?.occlusionState.contains(.visible) == true { mark(.window) }
                if recorded || marks[.window] != nil { CFRunLoopObserverInvalidate(observer) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        DispatchQueue.main.asyncAfter(deadline: .now() + giveUpAfter) { MainActor.assumeIsolated { record() } }
    }

    /// Call once the control socket listens. Requests are answered on the main queue, so the
    /// first could be answered when this block runs.
    static func socketListening() {
        DispatchQueue.main.async { MainActor.assumeIsolated { mark(.socket) } }
    }

    /// Call right after the saved sessions were recreated.
    static func watchRestore(_ sessions: [TerminalSession]) {
        mark(.restore)
        let terminals = sessions.filter { $0.kind != .browser }
        let commands = terminals.filter { $0.kind == .server ? $0.spec.command != nil : $0.kind.isAgent && !$0.isAsleep }
        counts = (terminals.count, commands.count)
        guard !terminals.isEmpty else { mark(.terminals); mark(.restored); return }
        let watch = RestoredTerminalWatch(terminals: terminals.count, commands: commands.count, giveUpAfter: giveUpAfter) { step, time in
            DispatchQueue.main.async { MainActor.assumeIsolated { mark(step, at: time) } }
        }
        self.watch = watch
        watch.start()
    }

    private static func record() {
        guard !recorded else { return }
        recorded = true
        watch = nil
        var fields: [String: Any] = Dictionary(uniqueKeysWithValues: marks.map { ($0.key.rawValue, $0.value) })
        fields["terminals"] = counts.terminals
        fields["commands"] = counts.commands
        fields["complete"] = marks.count == Mark.allCases.count
        fields["pid"] = Int(getpid())
        EventLog.record("launch-timing", "Launch took \(marks[.window].map { "\($0) ms to the window" } ?? "over a minute to a window")", fields: fields)
    }

    /// Seconds since 1970, from the kernel's process table.
    private static let processStart: TimeInterval? = kernelProcess(getpid()).map {
        TimeInterval($0.kp_proc.p_starttime.tv_sec) + TimeInterval($0.kp_proc.p_starttime.tv_usec) / 1_000_000
    }
}

private func kernelProcess(_ pid: pid_t) -> kinfo_proc? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
    return info
}

/// Watches the restored terminals come up. Each is a child of Tako with a terminal of its own
/// (`login`), whose child is the shell; a command the shell runs takes the terminal's foreground
/// process group. Polls a handful of processes every 20 ms, only until all are up.
private final class RestoredTerminalWatch: @unchecked Sendable {
    typealias Step = @Sendable (LaunchTiming.Mark, TimeInterval) -> Void

    private let queue = DispatchQueue(label: "dev.tako.launch-timing", qos: .userInitiated)
    private let terminals: Int
    private let commands: Int
    private let deadline: Date
    private let step: Step
    private let ownTTY = kernelProcess(getpid())?.kp_eproc.e_tdev ?? -1
    private var timer: DispatchSourceTimer?
    private var shellsUp = false
    /// Each terminal's foreground command and when it was first seen.
    private var foreground: [pid_t: (group: pid_t, since: TimeInterval)] = [:]
    /// Programs a shell's prompt runs (git, a version manager) take the foreground briefly too.
    private static let settled: TimeInterval = 0.25

    init(terminals: Int, commands: Int, giveUpAfter: TimeInterval, step: @escaping Step) {
        self.terminals = terminals
        self.commands = commands
        self.step = step
        deadline = Date().addingTimeInterval(giveUpAfter)
    }

    deinit { timer?.cancel() }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    private func poll() {
        let now = Date()
        guard now < deadline else { timer?.cancel(); return }
        let time = now.timeIntervalSince1970
        var shells = 0
        for root in Self.children(of: getpid()) {
            guard let info = kernelProcess(root), info.kp_eproc.e_tdev != -1, info.kp_eproc.e_tdev != ownTTY else { continue }
            let own = Self.children(of: root)
            guard !own.isEmpty else { continue }
            shells += 1
            let group = info.kp_eproc.e_tpgid
            guard group > 0, group != root, !own.contains(group) else { foreground[root] = nil; continue }
            if foreground[root]?.group != group { foreground[root] = (group, time) }
        }
        if !shellsUp, shells >= terminals {
            shellsUp = true
            step(.terminals, time)
        }
        let running = foreground.values.filter { time - $0.since >= Self.settled }
        guard shellsUp, running.count >= commands else { return }
        step(.restored, running.map(\.since).max() ?? time)
        timer?.cancel()
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 512)
        let count = proc_listchildpids(pid, &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return count > 0 ? Array(pids.prefix(min(Int(count), pids.count))) : []
    }
}
