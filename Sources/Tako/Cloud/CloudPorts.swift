import Foundation

/// Dev servers on boxes, opened on this Mac: from each poll of a box, which ports its agents
/// listen on; a forward for each (`PortForwarder`); and their numbers on the agents' cards. A port
/// that listens says nothing about work, so none of this reaches the idle rules.
@MainActor
final class CloudPorts {
    /// An agent that runs on the box.
    struct Agent {
        var id: UUID
        /// What the box may call it, see `BoxListener.owner`.
        var names: Set<String>
        /// Puts its ports on its card, as numbers of this Mac.
        var show: ([Int]) -> Void
        var note: (String) -> Void = { _ in }
    }

    /// Asks the ssh that holds a box's link; false when it said no, or there is none.
    typealias Run = @MainActor (_ box: String, PortForward.Action, PortForward) async -> Bool

    private struct Box {
        var forwarder: PortForwarder
        var project: String
        var host: String
        var agents: [Agent] = []
        var listeners: [BoxListener] = []
        var saidLimit = false

        func listeners(of agent: Agent) -> [BoxListener] { listeners.filter { agent.names.contains($0.owner) } }
    }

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
        var box = boxes[id] ?? Box(forwarder: forwarder(for: id), project: project, host: ForwardedPorts.host(project: name))
        let gone = box.agents.filter { old in !agents.contains { $0.id == old.id } }
        box.agents = agents
        box.listeners = listeners
        boxes[id] = box
        gone.forEach { $0.show([]) }
        box.forwarder.want(agents.flatMap(box.listeners(of:)))
        guard box.forwarder.leftOut > 0, !box.saidLimit else { return }
        boxes[id]?.saidLimit = true
        agents.first { !box.listeners(of: $0).isEmpty }?
            .note("The box has more than \(PortForwarder.limit) open ports; Tako opens \(PortForwarder.limit) of them on this Mac.")
    }

    /// The box is out of reach: its ports are gone from this Mac, and the numbers may go to others.
    func dropped(box id: String) { boxes[id]?.forwarder.dropped() }

    /// An agent's pane was closed.
    func closed(_ agent: UUID) {
        for (id, box) in boxes where box.agents.contains(where: { $0.id == agent }) {
            let left = box.agents.filter { $0.id != agent }
            boxes[id]?.agents = left
            box.forwarder.want(left.flatMap(box.listeners(of:)))
        }
    }

    private func forwarder(for id: String) -> PortForwarder {
        PortForwarder(isReserved: isReserved, run: { [run] in await run(id, $0, $1) }, changed: { [weak self] in self?.show(id) })
    }

    private func show(_ id: String) {
        guard let box = boxes[id] else { return }
        let ready = box.forwarder.ready
        ForwardedPorts.set(Dictionary(uniqueKeysWithValues: ready.map { (Int($0.local), .init(remote: Int($0.remote), host: box.host)) }), box: id,
                           project: box.project, agents: Set(box.agents.map(\.id)))
        for agent in box.agents {
            let ports = Set(box.listeners(of: agent).map(\.port))
            agent.show(ready.filter { ports.contains($0.remote) }.map { Int($0.local) })
        }
    }
}
