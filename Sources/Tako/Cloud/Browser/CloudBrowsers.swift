import AppKit
import CefKit
import Observation

extension ForwardedPorts {
    /// This Mac's port that leads to `port` on that box, or nil when there is none. `port` is the
    /// box's own number, or already this Mac's. Called off the main thread, which it may keep waiting.
    static func lead(to port: UInt16, box: String) -> UInt16? {
        if let local = local(for: Int(port), box: box) { return UInt16(exactly: local) }
        return leads(Int(port), to: box) ? port : nil
    }
}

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
        var profile: CefProfile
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

    @ObservationIgnored private(set) lazy var pageGuard = CloudPageGuard { [weak self] in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.closeAll() } }
    }

    /// The box an agent runs on. Agents on one box share its browsers' profile: whatever one has
    /// there, the others can take anyway.
    func box(of agent: UUID?) -> String? { agent.flatMap { CloudSessions.active?.boxID(of: $0) } }

    // MARK: - Profiles

    func profile(for key: String) async -> CefProfile? { await fence(key)?.profile }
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
        let reach = CloudBrowserReach(forward: { ForwardedPorts.lead(to: $0, box: key) }, grants: { grants.all }, isTakos: { OwnPorts.listens(on: $0) })
        let proxy = CloudBrowserProxy(reach: reach) { refusal in
            DispatchQueue.main.async { MainActor.assumeIsolated { CloudBrowsers.shared.note(refusal, box: key) } }
        }
        guard let port = await proxy.start() else { return nil }
        let profile = CefProfile.fenced(proxyPort: port)
        guard await profile.prepare() else {
            proxy.stop()
            return nil
        }
        return Fence(proxy: proxy, profile: profile, grants: grants)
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
            fences[key] = nil
        }
    }

    /// The connection that holds the pages' rules is gone, so the pages go too.
    private func closeAll() {
        for session in store?.sessions ?? [] where session.cloudPage != nil { (session.surface as? BrowserSurfaceView)?.goDormant() }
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

/// The ports this process listens on: Tako's bridge, Chromium's DevTools, the proxies.
enum OwnPorts {
    static func listens(on port: UInt16) -> Bool {
        let pid = getpid()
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
