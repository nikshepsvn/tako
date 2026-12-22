import AppKit
import CCefAppKit
import CefSwiftUI
import IOSurface

/// The cloud browsers' own Chromium (Sources/TakoBrowser): a process that starts with the first of
/// them and ends some seconds after the last page closed and the last box's sign-ins ended. A page that ends it takes the other cloud browsers
/// along, but not Tako, the user's browsers or anybody's agent.
///
/// It has nothing of the user's: no environment, no Keychain, a folder of its own that goes with it.
/// Tako speaks to it over its stdin and stdout, and takes pictures on a port the process is told of
/// there; the kernel says who sent each, and only its own count.
@MainActor
final class CloudChromium {
    static let shared = CloudChromium(program: Bundle.main.privateFrameworksURL?.appendingPathComponent("Tako Browser.app/Contents/MacOS/Tako Browser"),
                                      app: Bundle.main.bundleURL)

    /// How long it stays once nothing needs it.
    let lingers: TimeInterval
    /// How long Chromium gets to start.
    static let startSeconds: TimeInterval = 20
    /// It is asked whether it is there this often while a page is looked at or used, and ended when it
    /// didn't answer three times: its main thread is stuck, and with it every cloud browser.
    let askInterval: TimeInterval
    static let mostUnanswered = 3

    private let program: URL?
    private let app: URL
    private var running: CloudChromiumProcess?
    private var starting: Task<String?, Never>?
    /// Told once how the start went: nil, or the problem.
    private var onStarted: ((String?) -> Void)?
    private var tiles: [Int: CloudTile] = [:]
    /// The boxes' profiles it holds, by their proxy's port. They are in its memory only, so it stays for them.
    private var profiles: Set<UInt16> = []
    /// It ended by itself, and with it what was signed in to: for the browsers without a page.
    var onLostSignIns: ((String) -> Void)?
    private var lastNumber = 0
    private var ending: DispatchWorkItem?
    private var asking: Timer?
    private var unanswered = 0, isStuck = false
    /// Its memory when it was last asked.
    private var footprint: UInt64 = 0

    init(program: URL?, app: URL, lingers: TimeInterval = 10, askInterval: TimeInterval = 5) {
        (self.program, self.app, self.lingers, self.askInterval) = (program, app, lingers, askInterval)
    }

    /// Where the running one's DevTools listen. Nil when something else has the port: Chromium gets a
    /// moment to take it, as it does so only after it started.
    func devToolsPort() async -> Int? {
        for _ in 0..<30 {
            guard let running else { return nil }
            if running.isListening() { return running.devToolsPort }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
    var isRunning: Bool { running != nil }
    var pid: pid_t? { running?.pid }

    // MARK: - Pages

    /// Opens a page behind the proxy on `proxyPort`, starting the process first if need be. Nil once
    /// it was asked for, or what went wrong.
    func open(_ tile: CloudTile, at address: URL, proxyPort: UInt16) async -> String? {
        ending?.cancel()
        ending = nil
        if let problem = await start() {
            endSoon()
            return problem
        }
        guard let running, !tile.isClosed else {
            endSoon()
            return "It was closed."
        }
        lastNumber += 1
        let number = lastNumber
        tiles[number] = tile
        profiles.insert(proxyPort)
        tile.connect { [weak self, weak running] command in
            guard let self, let running, self.running === running else { return }
            running.send(.init(page: number, command: command))
            if case .close = command { self.gone(number) }
        }
        running.send(.init(page: number, command: .open(address: address.absoluteString, proxyPort: proxyPort, frame: tile.frame)))
        tile.opened()
        keepAsking()
        return nil
    }

    /// The other profiles go, with what was signed in to there.
    func keep(only wanted: Set<UInt16>) {
        for port in profiles.subtracting(wanted) {
            profiles.remove(port)
            running?.send(.init(command: .forget(proxyPort: port)))
        }
        endSoon()
    }

    /// Closes a page Tako lost its hold on, which is also the first sign of Chromium's end. Its tile stays
    /// until one or the other is certain, and then says which.
    func letGo(_ tile: CloudTile) {
        guard let number = tiles.first(where: { $0.value === tile })?.key else { return }
        running?.send(.init(page: number, command: .close))
    }

    private func gone(_ number: Int) {
        tiles[number] = nil
        endSoon()
    }

    private func endSoon() {
        guard tiles.isEmpty, starting == nil else { return }
        asking?.invalidate()
        asking = nil
        guard profiles.isEmpty, ending == nil, running != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.tiles.isEmpty, self.profiles.isEmpty, self.starting == nil else { return }
                self.ending = nil
                self.running?.end()
                self.running = nil
            }
        }
        ending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lingers, execute: work)
    }

    // MARK: - The process

    private func start() async -> String? {
        if let starting { return await starting.value }
        if running != nil { return nil }
        let task = Task { await launch() }
        starting = task
        let problem = await task.value
        starting = nil
        return problem
    }

    private func launch() async -> String? {
        let failed = "The browser for cloud agents didn't start"
        guard let program, let port = OwnPorts.free(),
              let process = CloudChromiumProcess(program: program, app: app, devToolsPort: port) else { return failed + ". Reload to try again." }
        running = process
        (unanswered, isStuck, footprint) = (0, false, 0)
        process.onLine = { [weak self, weak process] message in
            guard let self, let process, self.running === process else { return }
            self.received(message)
        }
        process.onPicture = { [weak self, weak process] number, part, surface in
            guard let self, let process, self.running === process else { return }
            self.tiles[number]?.show(surface, part: part)
        }
        process.onEnd = { [weak self, weak process] end in
            guard let self, let process, self.running === process else { return }
            self.lost(end)
        }
        let problem = await withCheckedContinuation { continuation in
            onStarted = { continuation.resume(returning: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.startSeconds) { [weak self, weak process] in
                guard let self, let process, self.running === process else { return }
                self.started("it took too long")
            }
        }
        guard let problem else { return nil }
        if running === process { running = nil }
        process.end()
        return "\(failed): \(problem). Reload to try again."
    }

    private func started(_ problem: String?) {
        let told = onStarted
        onStarted = nil
        told?(problem)
    }

    private func received(_ message: BrowserWire.FromBrowser) {
        unanswered = 0
        switch message.event {
        case .ready: started(nil)
        case .failed(let problem): started(String(problem.prefix(300)))
        case .alive: break
        case .closed:
            let tile = tiles[message.page]
            gone(message.page)
            tile?.lost("Chromium closed the page.")
        default: tiles[message.page]?.received(message.event)
        }
    }

    /// The process ended without being told to.
    private func lost(_ end: CloudChromiumEnd) {
        running = nil
        asking?.invalidate()
        asking = nil
        started("it stopped at once")
        let left = tiles.values
        let hadSignIns = !profiles.isEmpty
        (tiles, profiles) = ([:], [])
        let why = isStuck ? "it didn't answer for \(Int(askInterval) * Self.mostUnanswered) seconds, so Tako ended it" : end.why(lastFootprint: footprint)
        if hadSignIns { onLostSignIns?(Self.stopped(why)) }
        for tile in left { tile.lost(Self.stopped(why)) }
    }

    static func stopped(_ why: String) -> String {
        "The browser of your cloud agents stopped: \(why). What you had signed in to there is gone. "
            + "Your other browsers and all agents go on."
    }

    private func keepAsking() {
        guard asking == nil else { return }
        let timer = Timer(timeInterval: askInterval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.ask() } }
        timer.tolerance = askInterval / 5
        RunLoop.main.add(timer, forMode: .common)
        asking = timer
    }

    private func ask() {
        guard let running, tiles.values.contains(where: \.isNeeded) else { return unanswered = 0 }
        guard unanswered < Self.mostUnanswered else {
            isStuck = true
            return running.kill()
        }
        unanswered += 1
        footprint = ProcessUsage.read(running.pid)?.footprint ?? 0
        running.send(.init(command: .areYouThere))
    }
}

/// How the process ended, for the user.
struct CloudChromiumEnd: Equatable {
    /// A healthy one stays far below this; one that a page floods passes it in a second or two.
    static let muchMemory: UInt64 = 2 << 30

    /// The exit code, or the signal.
    var status: Int32
    var isSignal: Bool

    func why(lastFootprint: UInt64) -> String {
        if lastFootprint >= Self.muchMemory { return String(format: "it had grown to %.1f GB of memory", Double(lastFootprint) / Double(1 << 30)) }
        guard isSignal else { return "it ended by itself (code \(status))" }
        return [SIGKILL, SIGTERM, SIGINT, SIGHUP].contains(status) ? "something on this Mac ended it" : "it crashed (signal \(status))"
    }
}

/// One run of it: the process, its pipes, and the port pictures come in on.
final class CloudChromiumProcess: @unchecked Sendable {
    let devToolsPort: Int
    /// All called on the main thread.
    @MainActor var onLine: ((BrowserWire.FromBrowser) -> Void)?
    @MainActor var onPicture: ((_ page: Int, _ part: UInt32, IOSurfaceRef) -> Void)?
    @MainActor var onEnd: ((CloudChromiumEnd) -> Void)?

    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let writes = DispatchQueue(label: "dev.tako.cloud-chromium.input", qos: .userInteractive)
    private let folder: URL
    private let pictures: DispatchSourceMachReceive
    private let latest = LatestPictures()

    @MainActor init?(program: URL, app: URL, devToolsPort: Int) {
        let name = "dev.tako.pictures." + UUID().uuidString, port = surface_port_listen(name)
        guard port != MACH_PORT_NULL else { return nil }
        self.devToolsPort = devToolsPort
        folder = BrowserFolder.new()
        pictures = DispatchSource.makeMachReceiveSource(port: port, queue: DispatchQueue(label: "dev.tako.cloud-chromium.pictures", qos: .userInteractive))
        pictures.setCancelHandler { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }

        process.executableURL = program
        process.arguments = []
        // Chromium's allocator is incompatible with the Nano malloc zone.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "MallocNanoZone": "0"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .userInteractive
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let writing = input.fileHandleForWriting, reading = output.fileHandleForReading
        // Nothing else Tako starts may hold these, or the process would outlive Tako; and a write to one
        // that just ended must be an error, not a signal.
        for handle in [writing, reading] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(writing.fileDescriptor, F_SETNOSIGPIPE, 1)

        nonisolated(unsafe) var lines = WireLines(limit: BrowserWire.longestLine)
        let decoder = JSONDecoder()
        reading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return handle.readabilityHandler = nil }
            let messages = lines.read(data).compactMap { $0.flatMap { try? decoder.decode(BrowserWire.FromBrowser.self, from: $0) } }
            guard !messages.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { messages.forEach { self?.onLine?($0) } } }
        }
        // Holds this until the process ended, so that what is left of it is always cleared away.
        // Foundation doesn't promise a thread, and clearing away can wait for a helper's last writes.
        process.terminationHandler = { [self] _ in DispatchQueue.global(qos: .userInitiated).async { ended() } }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try process.run()
        } catch {
            process.terminationHandler = nil
            pictures.resume()
            pictures.cancel()
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        let sender = process.processIdentifier
        OwnPorts.also(sender)
        pictures.setEventHandler { [weak self] in self?.takePictures(on: port, from: sender) }
        pictures.resume()
        write(BrowserWire.line(BrowserWire.Start(pictures: name, folder: folder.path, devToolsPort: devToolsPort, app: app.path)))
    }

    var pid: pid_t { process.processIdentifier }

    @MainActor private var wasListening = false
    /// Whether it is this process that listens on the port it was given.
    @MainActor func isListening() -> Bool {
        if !wasListening { wasListening = OwnPorts.listens(on: UInt16(devToolsPort), pid: pid) }
        return wasListening
    }

    func send(_ message: BrowserWire.ToBrowser) { write(BrowserWire.line(message)) }

    private func write(_ line: Data) {
        writes.async { [input] in try? input.fileHandleForWriting.write(contentsOf: line) }
    }

    /// It ends by itself when its stdin closes; one that doesn't in time is killed.
    func end() {
        writes.async { [input] in try? input.fileHandleForWriting.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [self] in if process.isRunning { kill() } }
    }

    /// With its helpers, which are in its process group.
    func kill() {
        if let group = ProcessGroup.led(by: pid) { killpg(group, SIGKILL) } else if process.isRunning { Darwin.kill(pid, SIGKILL) }
    }

    private func ended() {
        process.terminationHandler = nil
        // A helper in an endless loop doesn't notice that the process is gone.
        if let group = ProcessGroup.led(by: pid) { killpg(group, SIGKILL) }
        OwnPorts.no(longer: pid)
        pictures.cancel()
        output.fileHandleForReading.readabilityHandler = nil
        let end = CloudChromiumEnd(status: process.terminationStatus, isSignal: process.terminationReason == .uncaughtSignal)
        DispatchQueue.main.async { [self] in MainActor.assumeIsolated { onEnd?(end) } }
        // A helper may still be writing its last.
        dispatchPrecondition(condition: .notOnQueue(.main))
        for _ in 0..<20 {
            try? FileManager.default.removeItem(at: folder)
            guard FileManager.default.fileExists(atPath: folder.path) else { break }
            usleep(50_000)
        }
    }

    // MARK: - Pictures

    private func takePictures(on port: mach_port_t, from sender: pid_t) {
        var picture = SurfacePicture()
        while true {
            let result = surface_port_receive(port, &picture)
            if result == KERN_INVALID_ARGUMENT { continue }
            guard result == KERN_SUCCESS else { return }
            defer { mach_port_deallocate(mach_task_self_, picture.surface) }
            guard picture.sender == sender, let surface = IOSurfaceLookupFromMachPort(picture.surface) else { continue }
            guard latest.put(surface, page: picture.page, part: picture.part) else { continue }
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    for (key, surface) in latest.take() { onPicture?(Int(key.page), key.part, surface) }
                }
            }
        }
    }
}

/// The newest picture of each page: when the main thread is behind, the ones between are skipped.
private final class LatestPictures: @unchecked Sendable {
    struct Key: Hashable { var page: UInt32, part: UInt32 }
    private let lock = NSLock()
    private var waiting: [Key: IOSurfaceRef] = [:]

    /// True when nobody is on the way to take them yet.
    func put(_ surface: IOSurfaceRef, page: UInt32, part: UInt32) -> Bool {
        lock.withLock {
            defer { waiting[Key(page: page, part: part)] = surface }
            return waiting.isEmpty
        }
    }

    func take() -> [Key: IOSurfaceRef] { lock.withLock { defer { waiting = [:] }; return waiting } }
}
