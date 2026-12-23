import AppKit
import Observation

/// The browsers of cloud agents: one empty profile per box, kept in memory only, whose only
/// way out is a proxy of its own (CloudBrowserReach).
@MainActor @Observable
final class CloudBrowsers {
    static let shared = CloudBrowsers()

    /// Off with `defaults write <Tako's bundle id> cloudBrowser -bool NO`: agents on boxes then
    /// have no browser on this Mac.
    nonisolated static var isOn: Bool { UserDefaults.standard.object(forKey: "cloudBrowser") as? Bool ?? true }

    /// Tabs one agent may have open; each is a renderer on this Mac.
    static let maxTabs = 4

    private struct Fence {
        var proxy: CloudBrowserProxy
        /// Where it listens. The box's profile in the cloud browsers' Chromium goes by it (CloudChromium).
        var port: UInt16
        var grants: Grants
        /// The latest addresses refused that the user could open, newest last.
        var refused: [CloudBrowserReach.Refusal] = []
    }

    /// What the user opened by a click, read on the proxy's threads.
    private final class Grants: @unchecked Sendable {
        private let lock = NSLock()
        private var open: Set<CloudBrowserReach.Grant> = []
        var all: Set<CloudBrowserReach.Grant> { lock.withLock { open } }
        func add(_ grant: CloudBrowserReach.Grant) { lock.withLock { _ = open.insert(grant) } }
    }

    private var fences: [String: Fence] = [:]
    @ObservationIgnored private var preparing: [String: Task<Fence?, Never>] = [:]
    @ObservationIgnored weak var store: SessionStore? {
        didSet { CloudChromium.shared.onLostSignIns = { [weak self] in self?.lostSignIns($0, behind: $1) } }
    }

    /// The box an agent runs on. Agents on one box share its browsers' profile: whatever one has
    /// there, the others can take anyway.
    func box(of agent: UUID?) -> String? {
        #if DEBUG
        if let stubBox { return stubBox }
        #endif
        return agent.flatMap { CloudSessions.active?.boxID(of: $0) }
    }

    #if DEBUG
    /// Every agent's box, for checks without one (Tests/BrowserLive).
    @ObservationIgnored var stubBox: String?
    #endif

    // MARK: - Fences

    func proxyPort(for key: String) async -> UInt16? { await fence(key)?.port }
    func proxy(for key: String) -> CloudBrowserProxy? { fences[key]?.proxy }

    private func fence(_ key: String) async -> Fence? {
        if let known = fences[key] { return known }
        if let preparing = preparing[key] { return await preparing.value }
        let task = Task { await prepare(key) }
        preparing[key] = task
        let fence = await task.value
        preparing[key] = nil
        fences[key] = fence
        return fence
    }

    private func prepare(_ key: String) async -> Fence? {
        let grants = Grants()
        let ports = CloudBrowserPorts { ForwardedPorts.lead(to: $0, box: key) }
        let reach = CloudBrowserReach(forward: { ports.lead(to: $0) }, grants: { grants.all }, isTakos: { OwnPorts.listens(on: $0) })
        let proxy = CloudBrowserProxy(reach: reach) { refusal in
            DispatchQueue.main.async { MainActor.assumeIsolated { CloudBrowsers.shared.note(refusal, box: key) } }
        }
        guard let port = await proxy.start() else { return nil }
        return Fence(proxy: proxy, port: port, grants: grants)
    }

    /// A cloud browser closed. A closed agent's helper goes too, and with the last one of a
    /// box's agents its sign-ins (`endSignIns`).
    func browserClosed() {
        // The session leaves the store after its surface.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.tidy() } }
    }

    func tidy() {
        guard let sessions = store?.sessions else { return }
        let agents = Set(sessions.map(\.id))
        Task { await CloudBrowserServer.shared.tidy(open: agents) }
        endSignIns()
    }

    // MARK: - Sign-ins

    /// Whether an agent can still use what was signed in to in its browser, and where.
    struct Use: Equatable {
        /// The box its browser opened for.
        var box: String?
        /// The box it runs on now, if that runs.
        var agentsBox: String?
        /// It exited, sleeps or was closed.
        var isOver: Bool
    }

    /// The boxes whose sign-ins stay: those where an agent with a browser still runs. Its page may
    /// be closed meanwhile, to save memory.
    nonisolated static func kept(_ uses: [Use]) -> Set<String> {
        Set(uses.compactMap { $0.isOver || $0.box != $0.agentsBox ? nil : $0.box })
    }

    /// Ends a box's sign-ins, and what the user had opened to it, with the last agent there that has
    /// a browser. Looked at with every process poll, as an agent can end in many ways.
    func endSignIns() {
        guard !fences.isEmpty || CloudChromium.shared.isRunning, let sessions = store?.sessions else { return }
        let agents = Dictionary(sessions.filter { $0.kind.isAgent }.map { ($0.id, $0) }) { first, _ in first }
        let pages = sessions.compactMap(\.cloudPage)
        let kept = Self.kept(pages.map { page in
            Use(box: page.box, agentsBox: box(of: page.owner), isOver: page.owner.flatMap { agents[$0] }?.isOver ?? true)
        })
        for page in pages { if let box = page.box, !kept.contains(box) { page.signInsEnded() } }
        for (key, fence) in fences where !kept.contains(key) {
            fence.proxy.stop()
            fences[key] = nil
            CloudSessions.active?.ports.stopBrowsing(box: key)
        }
        CloudChromium.shared.keep(only: Set(fences.values.map(\.port)))
    }

    /// Chromium ended, or one box's part of it, while these browsers had no page that could say so.
    private func lostSignIns(_ text: String, behind port: UInt16?) {
        for page in store?.sessions.compactMap(\.cloudPage) ?? [] where page.tile == nil && page.problem == nil {
            if let box = page.box, port == nil || fences[box]?.port == port { page.onNote?(text) }
        }
    }

    // MARK: - What the user may open

    private func note(_ refusal: CloudBrowserReach.Refusal, box key: String) {
        guard var fence = fences[key], !fence.refused.contains(refusal) else { return }
        fence.refused = fence.refused.suffix(4) + [refusal]
        fences[key] = fence
    }

    func refused(in key: String) -> [CloudBrowserReach.Refusal] {
        guard let fence = fences[key] else { return [] }
        let open = fence.grants.all
        return fence.refused.filter { refusal in fence.proxy.reach.grant(for: refusal).map { !open.contains($0) } ?? false }
    }

    /// Asks first, naming what it means.
    func allow(_ refusal: CloudBrowserReach.Refusal, box key: String) {
        guard let fence = fences[key], let grant = fence.proxy.reach.grant(for: refusal) else { return }
        let alert = NSAlert()
        alert.messageText = "Let the agents on this box open \(refusal.address)?"
        alert.informativeText = "Everything that runs on the box can then read it and act on it through this browser, for as long as an agent there has one."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Allow")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        fence.grants.add(grant)
    }
}

private extension TerminalSession {
    var isOver: Bool { if case .exited = state { true } else { isAsleep } }
}

/// The ports Tako listens on: its bridge, the DevTools of both its Chromiums, the proxies.
enum OwnPorts {
    private final class Others: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: Set<pid_t> = []
        var all: Set<pid_t> { lock.withLock { pids } }
        func change(_ change: (inout Set<pid_t>) -> Void) { lock.withLock { change(&pids) } }
    }
    private static let others = Others()

    /// A process of Tako's whose ports count as its own, until `no(longer:)`.
    static func also(_ pid: pid_t) { others.change { _ = $0.insert(pid) } }
    static func no(longer pid: pid_t) { others.change { _ = $0.remove(pid) } }

    static func listens(on port: UInt16) -> Bool {
        listens(on: port, pid: getpid()) || others.all.contains { listens(on: port, pid: $0) }
    }

    /// A loopback port nothing listens on now.
    static func free() -> Int? {
        let file = socket(AF_INET, SOCK_STREAM, 0)
        guard file >= 0 else { return nil }
        defer { close(file) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) { pointer -> Int? in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(file, $0, length) == 0 && getsockname(file, $0, &length) == 0 }
                ? Int(UInt16(bigEndian: pointer.pointee.sin_port)) : nil
        }
    }

    /// Yes when it can't be told.
    static func listens(on port: UInt16, pid: pid_t) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return true }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        guard filled > 0 else { return true }
        for file in files.prefix(Int(filled) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let wanted = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted, info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            if tcp.tcpsi_state == Int32(TSI_S_LISTEN), UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) == port { return true }
        }
        return false
    }
}
