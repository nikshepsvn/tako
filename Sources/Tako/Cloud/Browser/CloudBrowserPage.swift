import AppKit
import CefSwiftUI
import Observation

/// What makes one browser session a cloud agent's: its box's fenced profile, a page Tako
/// knows by Chromium's id, and a load only once both hold. If either can't be had it stays
/// closed and says why; it never opens as one of the user's browsers.
@MainActor @Observable
final class CloudBrowserPage {
    /// The cloud agent it belongs to.
    let owner: UUID?
    /// The box whose agents share the profile, once it has opened.
    private(set) var box: String?
    let tag: String
    /// Set while the page is open and fenced.
    private(set) var tab: DevToolsGate.Tab?
    /// Why it isn't open, for the pane and the agent.
    private(set) var problem: String?
    /// What to show once it is.
    private(set) var wanted: URL?
    @ObservationIgnored private weak var surface: BrowserSurfaceView?
    @ObservationIgnored private var opening: Task<Bool, Never>?
    /// Holds the page's rules for as long as it is open.
    @ObservationIgnored private var pageGuard: (nonce: String, connection: CloudPageGuard)?

    init(session: UUID, owner: UUID?, url: URL?) {
        self.owner = owner
        tag = BrowserToolList.cloudTagPrefix + session.uuidString
        wanted = url
    }

    /// Tako's own empty page, which counts as blank.
    static func isOwn(_ url: URL?) -> Bool { url?.absoluteString.hasPrefix("about:blank#tako-") == true }

    func attach(_ surface: BrowserSurfaceView) {
        self.surface = surface
        let model = surface.model
        model.onNavigationDecision = { url in CloudBrowserTools.isInPage(url) ? .allow : .cancel }
        // One page, one tile: what would open a window opens here.
        model.onWindowOpen = { ["http", "https"].contains($0.targetURL?.scheme?.lowercased()) ? .openInCurrentBrowser : .deny }
        model.onDownloadDecision = { _, _ in .deny }
        // A dialog would stop the app until somebody clicks. The gate tells the agent it was there.
        model.onJSDialog = { ($0.kind != .prompt, nil) }
        model.showsFileDialogs = false
    }

    /// What the address bar and the start page load.
    func load(_ url: URL) {
        guard CloudBrowserTools.isPage(url.absoluteString) else { return NSSound.beep() }
        guard tab == nil else { surface?.model.load(url); return }
        wanted = url
        Task { await open() }
    }

    /// True once the page is open behind its fence. Callers at the same time share one try.
    func open() async -> Bool {
        if tab != nil { return true }
        if let opening { return await opening.value }
        let task = Task { await start() }
        opening = task
        defer { opening = nil }
        return await task.value
    }

    private func start() async -> Bool {
        guard let surface else { return false }
        problem = nil
        guard let box = CloudBrowsers.shared.box(of: owner) else { return fail("Its agent isn't connected to its cloud box. Open a page once it is.") }
        self.box = box
        guard AgentBrowser.shared.start() else { return fail(AgentBrowser.shared.startError ?? "Chromium didn't start.") }
        guard let profile = await CloudBrowsers.shared.profile(for: box) else {
            return fail("Tako couldn't set up a browser that is kept apart from this Mac, so it stays closed.")
        }
        let nonce = UUID().uuidString
        surface.model.options.profile = profile
        surface.model.url = CloudPageGuard.address(nonce: nonce)
        surface.showPage()
        let pageGuard = CloudPageGuard { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.unguarded(nonce) } } }
        self.pageGuard = (nonce, pageGuard)
        guard let browser = await DevToolsSocket.browserAddress(port: AgentBrowser.port),
              let tab = await pageGuard.adopt(nonce: nonce, tag: tag, browser: browser) else {
            surface.goDormant()
            return fail("Chromium didn't open the page in time. Try again.")
        }
        BrowserJanitor.shared.noteCloudPage(tab.page)
        // Closed while it opened.
        guard surface.isLive else { return false }
        self.tab = tab
        surface.refreshPane()
        if let wanted { surface.model.load(wanted) }
        return true
    }

    private func fail(_ text: String) -> Bool {
        problem = text
        surface?.refreshPane()
        return false
    }

    /// The connection that holds the page's rules is gone, so the page goes too.
    private func unguarded(_ nonce: String) {
        guard pageGuard?.nonce == nonce else { return }
        surface?.goDormant()
    }

    /// The page went: closed to save memory, or its session did. It reopens where it was.
    func closed() {
        if let url = surface?.model.url, tab != nil { wanted = Self.isOwn(url) ? nil : url }
        tab = nil
        pageGuard?.connection.close()
        pageGuard = nil
    }
}
