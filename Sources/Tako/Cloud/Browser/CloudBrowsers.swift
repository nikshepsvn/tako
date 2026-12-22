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
    @ObservationIgnored weak var store: SessionStore?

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

    /// A cloud browser closed. A closed agent's helper goes too, and with a box's last
    /// one its sign-ins and what the user had opened to it.
    func browserClosed() {
        // The session leaves the store after its surface.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.tidy() } }
    }

    func tidy() {
        guard let sessions = store?.sessions else { return }
        let agents = Set(sessions.map(\.id))
        Task { await CloudBrowserServer.shared.tidy(open: agents) }
        let used = Set(sessions.compactMap { $0.cloudPage?.box })
        for (key, fence) in fences where !used.contains(key) {
            fence.proxy.stop()
            CloudChromium.shared.forget(proxyPort: fence.port)
            fences[key] = nil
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
        alert.informativeText = "Everything that runs on the box can then read it and act on it through this browser, until the last browser of its agents closes."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Allow")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        fence.grants.add(grant)
    }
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
