import Foundation

/// Runs a child process and waits for it to end, for Tako and `ht`.
///
/// `Process.waitUntilExit()` is not used: on the main thread it returned about 72 ms after the
/// child had already gone (it naps in the run loop), and while it spins that loop other main-thread
/// work can run in the middle of the caller. Here one poll(2) watches the child's output, its
/// input and its exit together, so the call returns as soon as the child is done, a full pipe can
/// never block it, and the timeout holds even when something the child started keeps a pipe open.
enum ChildProcess {
    struct Result {
        var output = Data()
        /// What it wrote to standard error, when asked for.
        var errors = Data()
        /// Nil when a signal ended it, or it was still running when we gave up on it.
        var exitCode: Int32?
        var timedOut = false
        /// It wrote more than it was allowed to, and was stopped.
        var wroteTooMuch = false

        var succeeded: Bool { exitCode == 0 && !timedOut && !wroteTooMuch }
    }

    /// How long a child gets to end after SIGTERM before SIGKILL, and after that before the call
    /// returns without it.
    private static let grace: TimeInterval = 2
    /// How long to go on reading once the child has ended. What it wrote is already in the pipe;
    /// only a process it left behind can keep the pipe open longer.
    private static let drain: TimeInterval = 1

    /// Starts `process` (its executable, arguments, environment and folder set by the caller; its
    /// standard streams are set here) and blocks until it ends or `timeout` passes. On a timeout
    /// the child and its process group are stopped, and so they are once either stream is longer
    /// than `limit` bytes. Throws when it can't be started.
    static func run(_ process: Process, input: Data? = nil, capturesErrors: Bool = false,
                    timeout: TimeInterval? = nil, limit: Int? = nil) throws -> Result {
        let exit = try Exit()
        let output = Pipe(), errors = capturesErrors ? Pipe() : nil, stdin = input == nil ? nil : Pipe()
        process.standardOutput = output
        if let errors { process.standardError = errors } else { process.standardError = FileHandle.nullDevice }
        if let stdin { process.standardInput = stdin } else { process.standardInput = FileHandle.nullDevice }
        // Set before the start, so a child that ends at once is still noticed.
        process.terminationHandler = { exit.ended(with: $0.terminationReason == .exit ? $0.terminationStatus : nil) }
        try process.run()

        var streams = Streams(output: output.fileHandleForReading.fileDescriptor,
                              errors: errors?.fileHandleForReading.fileDescriptor, limit: limit ?? .max)
        if let input, let stdin { streams.feed(input, to: stdin.fileHandleForWriting) }
        // The handles own the descriptors polled below: keep them until the loop is over.
        return withExtendedLifetime((output, errors, stdin)) {
            wait(for: exit, pid: process.processIdentifier, streams: &streams, timeout: timeout)
        }
    }

    private static func wait(for exit: Exit, pid: pid_t, streams: inout Streams, timeout: TimeInterval?) -> Result {
        var deadline = timeout.map { now() + $0 }
        var hasEnded = false, timedOut = false, killed = false, wroteTooMuch = false
        while !(hasEnded && streams.outputsClosed) {
            hasEnded = streams.poll(exit: hasEnded ? nil : exit.descriptor, until: deadline) || hasEnded
            if hasEnded {
                if timedOut { break }
                // Set once: a leftover process that keeps writing must not keep extending it.
                if !streams.draining {
                    streams.draining = true
                    deadline = min(deadline ?? .infinity, now() + drain)
                }
            }
            if streams.wroteTooMuch, !wroteTooMuch {
                wroteTooMuch = true
                if !hasEnded, !timedOut { deadline = now() }
            }
            guard let limit = deadline, now() >= limit else { continue }
            if hasEnded || killed { break }
            exit.signal(timedOut ? SIGKILL : SIGTERM, pid: pid)
            killed = timedOut
            timedOut = true
            deadline = now() + grace
        }
        return Result(output: streams.output.data, errors: streams.errors?.data ?? Data(), exitCode: exit.code,
                      timedOut: timedOut && !wroteTooMuch, wroteTooMuch: wroteTooMuch)
    }

    /// Seconds that don't jump when the clock is set, and stand still while the Mac sleeps.
    fileprivate static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The child's end, as a descriptor that can be read once it is over.
    final class Exit: @unchecked Sendable {
        let descriptor: Int32
        private let lock = NSLock()
        private(set) var writeEnd: Int32
        private var isOver = false
        private var exitCode: Int32?

        init() throws {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE) }
            // Not for the programs Tako starts meanwhile. One forked just before this line still
            // gets both, which is why `ended` writes instead of only closing.
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            (descriptor, writeEnd) = (ends[0], ends[1])
        }

        deinit {
            close(descriptor)
            if writeEnd >= 0 { close(writeEnd) }
        }

        var code: Int32? { lock.lock(); defer { lock.unlock() }; return exitCode }

        func ended(with code: Int32?) {
            lock.lock()
            defer { lock.unlock() }
            guard !isOver else { return }
            isOver = true
            exitCode = code
            var over: UInt8 = 1
            _ = write(writeEnd, &over, 1)
            close(writeEnd)
            writeEnd = -1
        }

        /// Signals the child and what it started, but only while it is still ours: once it has
        /// ended its pid can belong to someone else. Under the lock, so it can't end in between.
        func signal(_ number: Int32, pid: pid_t) {
            lock.lock()
            defer { lock.unlock() }
            guard !isOver, pid > 1 else { return }
            // Foundation gives each child its own group; without one, only the child is ours.
            if getpgid(pid) == pid, pid != getpgrp() { _ = killpg(pid, number) } else { _ = kill(pid, number) }
        }
    }

    /// The child's standard streams, moved along by one poll at a time.
    private struct Streams {
        struct Reader {
            let descriptor: Int32
            let limit: Int
            var data = Data()
            var isOpen = true

            mutating func read(into buffer: inout [UInt8]) {
                let count = Foundation.read(descriptor, &buffer, buffer.count)
                // Past the limit it is only read, so that the child doesn't hang until it is stopped.
                if count > 0 { if data.count <= limit { data.append(contentsOf: buffer[0..<count]) } }
                else if count == 0 || (errno != EINTR && errno != EAGAIN) { isOpen = false }
            }
        }

        var output: Reader
        var errors: Reader?
        var draining = false
        private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        private var pending = Data()
        private var writer: FileHandle?

        init(output: Int32, errors: Int32?, limit: Int) {
            self.output = Reader(descriptor: output, limit: limit)
            self.errors = errors.map { Reader(descriptor: $0, limit: limit) }
        }

        var wroteTooMuch: Bool { output.data.count > output.limit || errors.map { $0.data.count > $0.limit } == true }
        var outputsClosed: Bool { !output.isOpen && errors?.isOpen != true }

        mutating func feed(_ input: Data, to handle: FileHandle) {
            let descriptor = handle.fileDescriptor
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            #if canImport(Darwin)
            // A child that ends without reading its input must not take the caller down.
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
            #endif
            pending = input
            writer = handle
            if input.isEmpty { stopWriting() }
        }

        /// Waits until something can be read or written, the child ends (`exit`), or `deadline`.
        /// Returns whether the child has ended.
        mutating func poll(exit: Int32?, until deadline: TimeInterval?) -> Bool {
            var watched: [pollfd] = []
            func watch(_ descriptor: Int32, _ events: Int32) {
                watched.append(pollfd(fd: descriptor, events: Int16(events), revents: 0))
            }
            if let exit { watch(exit, POLLIN) } else { stopWriting() }
            if output.isOpen { watch(output.descriptor, POLLIN) }
            if let errors, errors.isOpen { watch(errors.descriptor, POLLIN) }
            if let writer { watch(writer.fileDescriptor, POLLOUT) }
            let wait = deadline.map { Int32(max(0, min(($0 - ChildProcess.now()) * 1000, 60_000)).rounded(.up)) } ?? -1
            guard Foundation.poll(&watched, nfds_t(watched.count), wait) > 0 else { return false }
            var ended = false
            for item in watched where item.revents != 0 {
                if item.fd == exit { ended = true }
                else if item.fd == output.descriptor { output.read(into: &buffer) }
                else if item.fd == errors?.descriptor { errors?.read(into: &buffer) }
                else { write() }
            }
            return ended
        }

        private mutating func write() {
            guard let writer else { return }
            let count = pending.withUnsafeBytes { Foundation.write(writer.fileDescriptor, $0.baseAddress, min($0.count, 64 * 1024)) }
            if count > 0 { pending = Data(pending.dropFirst(count)) }
            else if errno == EINTR || errno == EAGAIN { return }
            if count <= 0 || pending.isEmpty { stopWriting() }
        }

        private mutating func stopWriting() {
            try? writer?.close()
            writer = nil
            pending = Data()
        }
    }
}
