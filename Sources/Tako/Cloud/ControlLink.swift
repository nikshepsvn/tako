import CryptoKit
import Foundation

/// The bridge's carrier to one box: a single `ssh -N -R 127.0.0.1:<boxPort>:127.0.0.1:<Bridge.port>`
/// that agents on the box reach Tako through (hooks, permissions, MCP). It is also the
/// ControlMaster the liveness poll (`tmux list-panes`) rides on, so the poll costs no new
/// connection. It reconnects with backoff while wanted. It dials the box's IPv6 alias at once and
/// changes to the IPv4 NAT alias when only that answers (BoxRoutes); when a try dies early, the
/// next one takes the other.
@MainActor
final class ControlLink {
    /// The bridge's port on every box (any fixed number: one Mac per box).
    nonisolated static let boxPort: UInt16 = 47_830

    let boxID: String
    let configPath: String
    let socketPath: String
    /// The box as it was last reached: its addresses change when it restarts.
    var endpoint: BoxEndpoint
    private let routes: BoxRoutes?
    /// Answered, but ssh got no further there: the next try takes the other, whatever answers.
    private var avoided: BoxRoute?
    /// ssh got through on this dial, so its address works even if the connection drops soon after.
    private var hasSignedIn = false
    private let localPort: () -> UInt16?
    private let onConnect: () -> Void
    /// Whether the box runs (nil: can't tell now). Asked before every redial, so a box that
    /// stopped is never dialed, let alone woken, by the link.
    private let boxIsUp: () async -> Bool?
    /// A dial is being prepared off the main thread.
    private var dialing = false
    /// Frees the box's bridge port when a stale tunnel holds it (a Mac that vanished, before
    /// sshd's keepalive notices).
    private let freePort: () async -> Void
    private var freeing = false
    private var process: Process?
    private var wanted = false
    private var attempt = 0
    private var aliasIndex = 0
    private var startedAt = Date.distantPast
    private var errors = ErrorTail()
    /// Polls in a row that got no answer from a link that looks up.
    private var missed = 0
    /// The look at the box under way, for everyone who asks meanwhile: each one is a session on
    /// this connection, and sshd allows ten.
    private var looking: Task<BoxSnapshot?, Never>?
    private let ssh: String
    private(set) var connected = false {
        didSet { if oldValue, !connected { onDrop() } }
    }
    /// The connection ended, and with it every port forwarded over it.
    var onDrop: () -> Void = {}

    init(endpoint: BoxEndpoint, configPath: String, socketPath: String,
         localPort: @escaping () -> UInt16? = { Bridge.port }, freePort: @escaping () async -> Void = {},
         boxIsUp: @escaping () async -> Bool? = { true }, ssh: String = ControlLink.sshPath,
         routes: BoxRoutes? = nil, onConnect: @escaping () -> Void) {
        boxID = endpoint.boxID
        self.endpoint = endpoint
        self.routes = routes
        self.configPath = configPath
        self.socketPath = socketPath
        self.localPort = localPort
        self.onConnect = onConnect
        self.freePort = freePort
        self.boxIsUp = boxIsUp
        self.ssh = ssh
    }

    nonisolated static let sshPath = "/usr/bin/ssh"

    private var aliases: [String] {
        [endpoint.ipv6 != nil ? endpoint.hostKeyAlias : nil, endpoint.host4 != nil ? endpoint.hostKeyAlias + "-4" : nil].compactMap { $0 }
    }

    var alias: String { aliases.isEmpty ? "" : aliases[aliasIndex % aliases.count] }

    /// The master's socket: in the per-user temp folder, since a Unix socket path is capped at
    /// 104 bytes and ssh adds 17 while binding. Tagged by Tako home, so copies never share one.
    nonisolated static func socketPath(boxID: String, home: String = ControlPaths.supportDirectory.path,
                                       temp: String = FileManager.default.temporaryDirectory.path) -> String {
        (temp as NSString).appendingPathComponent(socketPrefix(home: home) + boxID + ".sock")
    }

    nonisolated private static func socketPrefix(home: String) -> String {
        "tako-" + SHA256.hash(data: Data(home.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined() + "-"
    }

    /// The sockets this Tako home's links left in the temp folder.
    nonisolated static func leftoverSockets(home: String = ControlPaths.supportDirectory.path,
                                            temp: String = FileManager.default.temporaryDirectory.path) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temp)) ?? []
        return names.filter { $0.hasPrefix(socketPrefix(home: home)) && $0.hasSuffix(".sock") }.sorted()
            .map { (temp as NSString).appendingPathComponent($0) }
    }

    /// Ends the ssh master that owns `socket`, by asking it through that socket: never by name,
    /// pid or port, so it can't be another program. Blocks up to 5 s; off the main thread.
    nonisolated static func endMaster(at socket: String) {
        guard FileManager.default.fileExists(atPath: socket) else { return }
        runSSH(["-F", "/dev/null", "-o", "ControlPath=\(socket)", "-O", "exit", "tako"])
        try? FileManager.default.removeItem(atPath: socket)
    }

    nonisolated static func arguments(configPath: String, socketPath: String, alias: String, boxPort: UInt16, localPort: UInt16) -> [String] {
        ["-F", configPath, "-N", "-T",
         "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
         "-o", "ControlMaster=yes", "-o", "ControlPath=\(socketPath)", "-o", "ControlPersist=no",
         "-R", "127.0.0.1:\(boxPort):127.0.0.1:\(localPort)", alias]
    }

    /// The poll's command (`BoxSnapshot`), through the master.
    nonisolated static func pollArguments(configPath: String, socketPath: String, alias: String, work: Bool = false) -> [String] {
        askArguments(configPath: configPath, socketPath: socketPath, alias: alias, script: BoxSnapshot.script(work: work))
    }

    nonisolated static func askArguments(configPath: String, socketPath: String, alias: String, script: String) -> [String] {
        ["-F", configPath, "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-o", "ControlPath=\(socketPath)", alias, script]
    }

    /// Opens or closes one of the box's ports on this Mac, by asking the master for it.
    nonisolated static func forwardArguments(configPath: String, socketPath: String, alias: String,
                                             _ action: PortForward.Action, _ forward: PortForward) -> [String] {
        ["-F", configPath, "-o", "BatchMode=yes", "-o", "ControlPath=\(socketPath)", "-O", action.rawValue, "-L", forward.spec, alias]
    }

    /// Dials, unless the link is up and answers. An ssh whose network went away can look alive for
    /// a minute, and an agent started meanwhile would lose its first hooks.
    func start() {
        wanted = true
        guard let current = process else { return launch(checked: true) }
        guard connected else { return }
        Task { [weak self] in
            guard let self, await self.poll() == nil, self.process === current else { return }
            self.reconnect()
        }
    }

    func stop() {
        wanted = false
        connected = false
        process?.terminate()
        process = nil
    }

    /// Dials once the way is clear. `checked`: the caller just saw the box up; otherwise the
    /// provider is asked first, and a stopped box ends the link until a pane starts it again.
    private func launch(checked: Bool = false) {
        guard wanted, !aliases.isEmpty, !dialing else { return }
        dialing = true
        let socket = socketPath
        Task { [weak self] in
            let up: Bool?
            if checked { up = true } else { up = await self?.boxIsUp() }
            // A master left by an earlier Tako (quit hard, or crashed) still holds the box's port:
            // end it through its socket, then start fresh.
            if up == true { await Task.detached { Self.endMaster(at: socket) }.value }
            guard let self else { return }
            self.dialing = false
            guard self.wanted, self.process == nil else { return }
            switch up {
            case true?: self.dial()
            case false?: self.wanted = false
            case nil: self.retryLater()
            }
        }
    }

    private func dial() {
        guard let port = localPort() else {
            NSLog("Tako cloud: no bridge listener yet, so agents on \(boxID) can't reach Tako; trying again")
            return retryLater()
        }
        if let known = routes?.known(endpoint), known != avoided { take(known) }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: ssh)
        task.arguments = Self.arguments(configPath: configPath, socketPath: socketPath, alias: alias, boxPort: Self.boxPort, localPort: port)
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        let errors = ErrorTail()
        task.standardError = errors.pipe
        self.errors = errors
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(task) } }
        }
        do {
            try task.run()
        } catch {
            NSLog("Tako cloud: ssh for the bridge to \(boxID) didn't start: \(error)")
            return retryLater()
        }
        process = task
        hasSignedIn = false
        missed = 0
        startedAt = Date()
        waitUntilUp(task)
        lookForRoute(besides: task)
    }

    /// Only asked where both addresses exist.
    private func take(_ route: BoxRoute) { aliasIndex = route == .ipv6 ? 0 : 1 }

    /// While ssh dials, so that nothing waits for the look: ssh starts over only if the other
    /// address is the one that answers.
    private func lookForRoute(besides task: Process) {
        guard let routes, aliases.count == 2, routes.known(endpoint) == nil else { return }
        let endpoint = endpoint, avoided = avoided
        Task { [weak self] in
            guard let route = await routes.find(endpoint), route != avoided, let self, self.process === task, !self.connected,
                  self.aliasIndex % 2 != (route == .ipv6 ? 0 : 1), !FileManager.default.fileExists(atPath: self.socketPath) else { return }
            NSLog("Tako cloud: \(self.alias) doesn't answer, so the bridge link to \(self.boxID) takes the box's other address")
            self.process = nil
            task.terminate()
            self.take(route)
            self.dial()
        }
    }

    /// ssh -N says nothing when it's up, but it creates its master socket once it has signed in;
    /// a refused forward ends it right after. So: the socket is there, and ssh still runs two
    /// seconds later. (Time alone won't do: an unreachable box takes ssh 10 s to give up on.)
    private func waitUntilUp(_ task: Process, signedIn: Bool = false) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (signedIn ? 2 : 0.5)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.process === task, task.isRunning else { return }
                guard signedIn else {
                    self.hasSignedIn = FileManager.default.fileExists(atPath: self.socketPath)
                    return self.waitUntilUp(task, signedIn: self.hasSignedIn)
                }
                self.connected = true
                self.attempt = 0
                self.avoided = nil
                self.onConnect()
            }
        }
    }

    /// Drops the connection and dials again: after a sleep the old one is usually dead, and ssh
    /// would take its keepalives' minute to notice.
    func reconnect() {
        guard wanted else { return }
        attempt = 0
        if let process { process.terminate() } else { launch() }
    }

    private func ended(_ task: Process) {
        guard process === task else { return }
        process = nil
        connected = false
        routes?.forget(endpoint)
        guard wanted else { return }
        // Died before it was up: say why, and try the other address family next time.
        if Date().timeIntervalSince(startedAt) < 20 {
            let said = errors.text
            NSLog("Tako cloud: the bridge link to \(boxID) via \(alias) ended: \(said.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300))")
            if said.contains("remote port forwarding failed") {
                // The box is reachable; a stale tunnel holds the port. Same address next time.
                if !freeing {
                    freeing = true
                    Task { [weak self] in
                        await self?.freePort()
                        self?.freeing = false
                    }
                }
            } else if hasSignedIn, aliasIndex % 2 == 1 {
                // IPv4 worked and was cut off: leaving it for an IPv6 that may be dead costs ten seconds.
            } else {
                // ssh's words when no connection stood; BoxRoutes sees that for itself.
                let isUnreached = said.contains("connect to host")
                avoided = isUnreached || aliases.count < 2 ? nil : aliasIndex % 2 == 0 ? .ipv6 : .ipv4
                aliasIndex += 1
            }
        }
        retryLater()
    }

    private func retryLater() {
        attempt += 1
        let delay = min(30, 1 << min(attempt - 1, 5))
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wanted, self.process == nil else { return }
                self.launch()
            }
        }
    }

    /// Runs ssh for a quick local control command, at most 5 seconds.
    nonisolated private static func runSSH(_ args: [String]) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: sshPath)
        task.arguments = args
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return }
        let deadline = Date().addingTimeInterval(5)
        while task.isRunning, Date() < deadline { usleep(50_000) }
        if task.isRunning { task.terminate() }
    }

    /// The box command that ends whatever holds the bridge port: only Tako's tunnels use it.
    nonisolated static let freePortCommand = "pids=$(sudo -n ss -ltnpH 'sport = :\(boxPort)' 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); "
        + "[ -z \"$pids\" ] || sudo -n kill $pids"

    /// What one short command on the box prints, over this connection; nil when the link is down or
    /// it failed. Never dials.
    func ask(_ script: String, within seconds: Double) async -> String? {
        guard connected else { return nil }
        let args = Self.askArguments(configPath: configPath, socketPath: socketPath, alias: alias, script: script), ssh = ssh
        return await Task.detached { Self.output(of: ssh, args, within: seconds) }.value
    }

    /// A look at the box, or nil when the link is down or gave no answer in ten seconds. Two
    /// misses in a row end the connection and dial again. One look at a time: a second caller gets
    /// the answer of the first, which may be one without the work.
    func poll(work: Bool = false) async -> BoxSnapshot? {
        if let looking { return await looking.value }
        let look = Task { await self.look(work: work) }
        looking = look
        defer { looking = nil }
        return await look.value
    }

    private func look(work: Bool) async -> BoxSnapshot? {
        guard connected, let current = process else { return nil }
        let args = Self.pollArguments(configPath: configPath, socketPath: socketPath, alias: alias, work: work)
        let ssh = ssh
        let output = await Task.detached { Self.output(of: ssh, args, within: work ? 30 : 10) }.value
        guard process === current else { return nil }
        guard let snapshot = output.flatMap(BoxSnapshot.init) else {
            missed += 1
            if missed >= 2 { reconnect() }
            return nil
        }
        missed = 0
        return snapshot
    }

    /// Whether ssh did it. It answers at once: the box isn't asked, only the ssh on this Mac.
    func forward(_ action: PortForward.Action, _ forward: PortForward) async -> Bool {
        guard connected else { return false }
        let args = Self.forwardArguments(configPath: configPath, socketPath: socketPath, alias: alias, action, forward)
        let ssh = ssh
        return await Task.detached { Self.output(of: ssh, args, within: 5) }.value != nil
    }

    /// Standard output of a command that ended well in time, else nil.
    nonisolated static func output(of program: String, _ args: [String], within seconds: Double) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: program)
        task.arguments = args
        guard let result = try? ChildProcess.run(task, timeout: seconds), result.succeeded else { return nil }
        return String(decoding: result.output, as: UTF8.self)
    }
}

/// The end of what ssh says on stderr, read as it comes: a pipe nobody empties fills up and
/// stops the program writing to it.
private final class ErrorTail: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var tail = Data()

    init() {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { handle.readabilityHandler = nil; return }
            self.lock.withLock { self.tail = (self.tail + data).suffix(2048) }
        }
    }

    deinit { pipe.fileHandleForReading.readabilityHandler = nil }

    var text: String { lock.withLock { String(decoding: tail, as: UTF8.self) } }
}
