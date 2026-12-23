import Foundation

/// Dev servers on boxes: from each poll of a box, which ports its agents listen on, put on the
/// agents' cards; and a forward (`PortForwarder`) for each that the user opened, or a page in the
/// box's cloud browser did. A port that listens says nothing about work, so none of this reaches the idle rules.
@MainActor
final class CloudPorts {
    /// An agent that runs on the box.
    struct Agent {
        var id: UUID
        /// What the box may call it, see `BoxListener.owner`.
        var names: Set<String>
        /// Puts its ports on its card: those open here, as numbers of this Mac, and the others.
        var show: (_ open: [Int], _ onBox: [BoxPort]) -> Void
        var note: (String) -> Void = { _ in }
    }

    /// Asks the ssh that holds a box's link; false when it said no, or there is none.
    typealias Run = @MainActor (_ box: String, PortForward.Action, PortForward) async -> Bool

    private struct Box {
        /// What the user opened.
        var forwarder: PortForwarder
        /// What the box's browser needs: on numbers of its own, and on no card.
        var browsers: PortForwarder
        var project: String
        var host: String
        var agents: [Agent] = []
        var listeners: [BoxListener] = []

        @MainActor func listens(_ listeners: [BoxListener]) { [forwarder, browsers].forEach { $0.listens(listeners) } }
        func listeners(of agent: Agent) -> [BoxListener] { listeners.filter { agent.names.contains($0.owner) } }
    }

    /// Linux hands these out by itself: test runners and helpers, seldom a dev server.
    private static let firstEphemeral: UInt16 = 32_768

    private var boxes: [String: Box] = [:]
    private let isReserved: @MainActor (UInt16) -> Bool
    private let run: Run

    init(isReserved: @escaping @MainActor (UInt16) -> Bool = { _ in false }, run: @escaping Run) {
        self.isReserved = isReserved
        self.run = run
    }

    /// One poll of `box`, for the project with that key and folder name. A nil list means the box couldn't say, and changes nothing.
    func look(_ listeners: [BoxListener]?, box id: String, project: String, name: String, agents: [Agent]) {
        guard let listeners else { return }
        var box = boxes[id] ?? Box(forwarder: forwarder(for: id), browsers: forwarder(for: id, .random), project: project, host: ForwardedPorts.host(project: name))
        let gone = box.agents.filter { old in !agents.contains { $0.id == old.id } }
        box.agents = agents
        box.listeners = listeners
        boxes[id] = box
        gone.forEach { $0.show([], []) }
        box.listens(agents.flatMap(box.listeners(of:)))
    }

    /// The user opens one of the box's ports: this Mac's number for it.
    func open(_ remote: UInt16, box id: String) async -> Int? {
        guard let box = boxes[id], let owner = box.agents.first(where: { box.listeners(of: $0).contains { $0.port == remote } }) else { return nil }
        if let forward = await box.forwarder.open(remote) { return Int(forward.local) }
        owner.note("Tako couldn't open port \(remote) of the box on this Mac. Click it to try again; a box can have \(PortForwarder.limit) open at once.")
        return nil
    }

    /// A page in the box's browser opens one: a number that only its proxy is told.
    func browse(_ remote: UInt16, box id: String) async -> Int? {
        guard let box = boxes[id], let owner = box.agents.first(where: { box.listeners(of: $0).contains { $0.port == remote } }) else { return nil }
        if let forward = await box.browsers.open(remote) { return Int(forward.local) }
        owner.note("Tako couldn't open port \(remote) of the box for its browser.")
        return nil
    }

    /// Nobody on the box has a browser any more.
    func stopBrowsing(box id: String) { boxes[id]?.browsers.closeAll() }

    func close(_ remote: UInt16, box id: String) { boxes[id]?.forwarder.close(remote) }

    /// The box is out of reach: its ports are gone from this Mac, and the numbers may go to others.
    func dropped(box id: String) {
        boxes[id]?.listeners = []
        boxes[id]?.forwarder.dropped()
        boxes[id]?.browsers.dropped()
    }

    /// The box stopped. Its servers don't come back with it, so neither do their ports.
    func ended(box id: String) {
        boxes[id]?.listeners = []
        boxes[id]?.forwarder.ended()
        boxes[id]?.browsers.ended()
    }

    /// An agent's pane was closed.
    func closed(_ agent: UUID) {
        for (id, box) in boxes where box.agents.contains(where: { $0.id == agent }) {
            let left = box.agents.filter { $0.id != agent }
            boxes[id]?.agents = left
            // Out of reach, nothing is known to listen; the next poll says who still does.
            if !box.listeners.isEmpty { box.listens(left.flatMap(box.listeners(of:))) }
        }
    }

    private func forwarder(for id: String, _ numbers: PortForwarder.Numbers = .likeTheBox) -> PortForwarder {
        PortForwarder(numbers: numbers, isReserved: isReserved, run: { [run] in await run(id, $0, $1) }, changed: { [weak self] in self?.show(id) })
    }

    private func show(_ id: String) {
        guard let box = boxes[id] else { return }
        let ready = box.forwarder.ready
        ForwardedPorts.set(Dictionary(uniqueKeysWithValues: ready.map { (Int($0.local), .init(remote: Int($0.remote), host: box.host)) }), box: id,
                           project: box.project, agents: Set(box.agents.map(\.id)),
                           browsers: Dictionary(uniqueKeysWithValues: box.browsers.ready.map { (Int($0.local), Int($0.remote)) }))
        for agent in box.agents {
            let ports = Set(box.listeners(of: agent).map(\.port)), open = ready.filter { ports.contains($0.remote) }
            // Dev servers' usual ports come first.
            let onBox = ports.subtracting(open.map(\.remote)).sorted { ($0 >= Self.firstEphemeral ? 1 : 0, $0) < ($1 >= Self.firstEphemeral ? 1 : 0, $1) }
            agent.show(open.map { Int($0.local) }, onBox.map { BoxPort(box: id, remote: Int($0)) })
        }
    }
}

extension BoxPort {
    /// Opens it on this Mac, on its own number when that will do. Nil when it can't, which the
    /// agent's timeline says.
    @MainActor func open() async -> DevServer? {
        guard let port = UInt16(exactly: remote), let local = await CloudSessions.active?.ports.open(port, box: box) else { return nil }
        return DevServer(port: local)
    }

    @MainActor func close() {
        guard let port = UInt16(exactly: remote) else { return }
        CloudSessions.active?.ports.close(port, box: box)
    }
}

extension ForwardedPorts {
    /// For Tako's browser when an agent opens `localhost:<port>` of its box: this Mac's port that
    /// leads there, opened now, for that browser alone, if the user hadn't. `port` is the box's own
    /// number, or already this Mac's.
    /// Waits for ssh, so never call it on the main thread.
    static func lead(to port: UInt16, box: String) -> UInt16? {
        if let local = local(for: Int(port), box: box) ?? browsers(for: Int(port), box: box) { return UInt16(exactly: local) }
        guard !Thread.isMainThread else { return leads(Int(port), to: box) ? port : nil }
        final class Answer: @unchecked Sendable { var local: UInt16? }
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            answer.local = await CloudSessions.active?.ports.browse(port, box: box).flatMap(UInt16.init(exactly:))
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success else { return nil }
        return answer.local ?? (leads(Int(port), to: box) ? port : nil)
    }
}
