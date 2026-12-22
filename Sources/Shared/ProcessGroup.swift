import Darwin
import Foundation

/// Stops a child together with everything it started. Foundation's `Process` puts each child in
/// a process group of its own (pgid = its pid), and what it forks stays in that group: `npx`
/// runs `npm exec`, which runs the node server as a grandchild that killing `npx` alone leaves
/// running under launchd.
enum ProcessGroup {
    /// The group led by `pid`, or nil when there is none to signal: it is gone, or `pid` doesn't
    /// lead a group (so signalling the group would reach processes it didn't start), or the group
    /// is the caller's own.
    static func led(by pid: pid_t) -> pid_t? {
        guard pid > 1, pid != getpid(), pid != getpgrp() else { return nil }
        // A leader that exited leaves its group behind while members remain, and its pid can't
        // be reused until they're all gone, so the group still names what it started.
        let group = getpgid(pid)
        if group == pid || (group == -1 && errno == ESRCH && killpg(pid, 0) == 0) { return pid }
        return nil
    }

    static func isEmpty(_ group: pid_t) -> Bool {
        killpg(group, 0) != 0 && errno == ESRCH
    }

    /// SIGTERM to the group, then SIGKILL to whatever is still in it after `grace`. Blocks the
    /// caller for at most `grace`; returns early once the group is empty. A pid that leads no
    /// group gets the same two signals on its own.
    static func terminate(leader pid: pid_t, grace: TimeInterval) {
        guard let group = led(by: pid) else {
            if pid > 1, pid != getpid() { kill(pid, SIGTERM) }
            return
        }
        killpg(group, SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while !isEmpty(group), Date() < deadline { usleep(25_000) }
        if !isEmpty(group) { killpg(group, SIGKILL) }
    }

    /// `terminate` without blocking: the SIGKILL follows on a background queue.
    static func terminateSoon(leader pid: pid_t, grace: TimeInterval) {
        guard let group = led(by: pid) else {
            if pid > 1, pid != getpid() { kill(pid, SIGTERM) }
            return
        }
        killpg(group, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
            if !isEmpty(group) { killpg(group, SIGKILL) }
        }
    }
}

/// Notices when the process that started this one is gone. A stdio MCP server normally ends on
/// stdin's EOF, but a parent killed with SIGKILL (or a pipe some grandchild still holds open)
/// can leave it waiting forever under launchd.
enum ParentWatch {
    /// Whether a process started by `original` has been orphaned: re-parented to launchd, or to
    /// anyone other than the parent it started with.
    static func isOrphaned(original: pid_t, current: pid_t) -> Bool {
        current <= 1 || current != original
    }

    /// Calls `onOrphaned` once, on a background queue, when the parent exits; at once when it is
    /// already gone. The kernel tells, so a helper with nothing to do never wakes: every agent
    /// runs several. The slow check behind it is for a parent the kernel won't report on (one
    /// running as another user). Keep the returned watch for as long as it should run.
    static func start(fallback interval: TimeInterval = 60, onOrphaned: @escaping @Sendable () -> Void) -> Watch {
        let original = getppid()
        let watch = Watch(parent: original, interval: interval, onOrphaned: onOrphaned)
        watch.begin { isOrphaned(original: original, current: getppid()) }
        return watch
    }

    final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        private let exit: DispatchSourceProcess
        private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        private let interval: TimeInterval
        private var onOrphaned: (@Sendable () -> Void)?

        fileprivate init(parent: pid_t, interval: TimeInterval, onOrphaned: @escaping @Sendable () -> Void) {
            exit = DispatchSource.makeProcessSource(identifier: max(parent, 1), eventMask: .exit, queue: .global(qos: .utility))
            self.interval = interval
            self.onOrphaned = onOrphaned
        }

        fileprivate func begin(isOrphaned: @escaping @Sendable () -> Bool) {
            exit.setEventHandler { [weak self] in self?.fire() }
            // Once the kernel is watching: a parent that went before that sends no event.
            exit.setRegistrationHandler { [weak self] in if isOrphaned() { self?.fire() } }
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 200)))
            timer.setEventHandler { [weak self] in if isOrphaned() { self?.fire() } }
            exit.resume()
            timer.resume()
            if isOrphaned() { DispatchQueue.global(qos: .utility).async { self.fire() } }
        }

        private func fire() { take()?() }

        /// The handler, for whoever comes first.
        private func take() -> (@Sendable () -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            defer { onOrphaned = nil }
            exit.cancel()
            timer.cancel()
            return onOrphaned
        }

        func cancel() { _ = take() }
    }
}
