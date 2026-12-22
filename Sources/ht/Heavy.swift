import Darwin
import Foundation

/// How long `ht heavy` waits for a slot before running anyway.
private let heavyMaxWaitSeconds = 15 * 60
/// How often a waiting job says where it stands.
private let heavyNoticeSeconds = 20

/// `ht heavy -- <cmd…>`: waits for one of Tako's heavy-job slots, then execs the command in
/// place. The slot is leased to this pid, so it frees when the command exits. When Tako
/// isn't reachable the command runs right away: the queue is a courtesy, never a gate.
///
/// The wait can outlast an agent's shell, which stops a command after its own time limit. A
/// queued test run stopped that way looked like a test that hung, so while it waits it keeps
/// saying that it hasn't started, and what it is waiting for.
func runHeavy(_ args: [String]) -> Never {
    let command = args.first == "--" ? Array(args.dropFirst()) : args
    guard !command.isEmpty else { fail("usage: ht heavy -- <command…>") }
    var req = ControlRequest(cmd: .heavy)
    req.text = "acquire"
    req.pid = getpid()
    req.command = HeavyJob.name(command)
    let wait = HeavyWait()
    wait.begin()
    // Bounded: a queue that never moves (a stuck holder, a Tako that stopped answering) mustn't
    // hold the job forever, so after the wait it runs anyway.
    let response: ControlResponse?
    let asked = Date()
    do {
        response = try sendControlRequest(req, timeout: heavyMaxWaitSeconds)
    } catch SocketClientError.emptyResponse {
        // Also what Tako quitting mid-wait looks like; only a full wait is a timeout.
        let waited = Date().timeIntervalSince(asked) >= Double(heavyMaxWaitSeconds - 1)
        let why = waited ? "no heavy-job slot after \(heavyMaxWaitSeconds / 60) min" : "Tako stopped answering"
        FileHandle.standardError.write(Data("ht: \(why); running anyway\n".utf8))
        response = nil
    } catch {
        response = nil
    }
    wait.end()
    if let response, !response.ok {
        FileHandle.standardError.write(Data("ht: \(response.error ?? "no slot"); running anyway\n".utf8))
    }
    let argv = command.map { strdup($0) } + [nil]
    execvp(command[0], argv)
    fail("ht: \(command[0]): \(String(cString: strerror(errno)))", code: 127)
}

/// What a queued job says while it waits, and when it is stopped before it began.
private final class HeavyWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = true
    private var spoke = false
    private let began = Date()
    private let timer = DispatchSource.makeTimerSource(queue: .global())
    private var signals: [(number: Int32, previous: sig_t?, source: DispatchSourceSignal)] = []

    func begin() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            let previous = signal(number, SIG_IGN)
            // Already ignored (nohup): it stays that way.
            if unsafeBitCast(previous, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self) { continue }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in stopped(by: number) }
            source.resume()
            signals.append((number, previous, source))
        }
        timer.schedule(deadline: .now() + 1, repeating: .seconds(heavyNoticeSeconds), leeway: .seconds(1))
        timer.setEventHandler { [self] in report() }
        timer.resume()
    }

    /// The command keeps this process, so it gets the signals back as they were.
    func end() {
        lock.lock()
        waiting = false
        lock.unlock()
        timer.cancel()
        for entry in signals {
            entry.source.cancel()
            signal(entry.number, entry.previous)
        }
        if spoke { say("got a slot after \(seconds) s; starting") }
    }

    private var seconds: Int { Int(Date().timeIntervalSince(began)) }

    private func report() {
        var ask = ControlRequest(cmd: .heavy)
        ask.text = "place"
        ask.pid = getpid()
        let place = (try? sendControlRequest(ask, timeout: 5))?.text
        lock.lock()
        defer { lock.unlock() }
        guard waiting else { return }
        var line = "not started yet, waiting \(seconds) s for a heavy-job slot" + (place.map { ": " + $0 } ?? "")
        if !spoke { line += ". If your shell limits how long a command may run, stop this and run it in the background" }
        spoke = true
        say(line)
    }

    private func stopped(by number: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard waiting else { return }
        say("stopped after waiting \(seconds) s for a heavy-job slot. The command never started; run it again in the background so it can wait its turn")
        exit(128 + number)
    }

    private func say(_ text: String) {
        FileHandle.standardError.write(Data("ht: \(text)\n".utf8))
    }
}
