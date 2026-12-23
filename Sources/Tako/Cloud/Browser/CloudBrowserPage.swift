import AppKit
import CefSwiftUI
import Observation

/// What makes one browser session a cloud agent's: a page in the cloud browsers' own Chromium, in its
/// box's fenced profile, that Tako knows by Chromium's id, and a load only once all of that holds. If
/// it can't be had the tile stays closed and says why; it never opens as one of the user's browsers.
@MainActor @Observable
final class CloudBrowserPage {
    /// The cloud agent it belongs to.
    let owner: UUID?
    /// The box whose agents share the profile, once it has opened and until its sign-ins end.
    private(set) var box: String?
    let tag: String
    /// The page while there is one.
    private(set) var tile: CloudTile?
    /// Set while the page is open and fenced.
    private(set) var tab: DevToolsGate.Tab?
    /// It went without being closed. It comes back when somebody asks, not just because its tile shows:
    /// it may be the page that ended Chromium.
    @ObservationIgnored private(set) var waitsForReload = false
    /// Why it isn't open, for the pane and the agent.
    private(set) var problem: String?
    /// What to show once it is.
    private(set) var wanted: URL?
    /// What to say of a page whose process ended.
    private(set) var stop = BrowserStop.text(byGuard: false)
    /// For the session's notes.
    @ObservationIgnored var onNote: ((String) -> Void)?
    @ObservationIgnored private var refusedDownloads: [(name: String, at: Date)] = []
    @ObservationIgnored private weak var surface: BrowserSurfaceView?
    @ObservationIgnored private var opening: Task<Bool, Never>?
    /// Holds the page's rules for as long as it is open.
    @ObservationIgnored private var pageGuard: CloudPageGuard?

    init(session: UUID, owner: UUID?, url: URL?) {
        self.owner = owner
        tag = BrowserToolList.cloudTagPrefix + session.uuidString
        wanted = url
    }

    /// Tako's own empty page, which counts as blank.
    static func isOwn(_ url: URL?) -> Bool { url.map(CloudPageGuard.isOwn) == true }

    func attach(_ surface: BrowserSurfaceView) { self.surface = surface }

    /// What the address bar and the start page load.
    func load(_ url: URL) {
        guard CloudBrowserTools.isPage(url.absoluteString) else { return NSSound.beep() }
        guard tab == nil else { surface?.model.load(url); return }
        wanted = url
        Task { await open() }
    }

    func reload() {
        if tab == nil { Task { await open() } } else { surface?.model.reload() }
    }

    /// True once the page is open behind its fence. Callers at the same time share one try.
    @discardableResult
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
        waitsForReload = false
        surface.refreshPane()
        guard let box = CloudBrowsers.shared.box(of: owner) else { return fail("Its agent isn't connected to its cloud box. Open a page once it is.") }
        self.box = box
        guard let proxyPort = await CloudBrowsers.shared.proxyPort(for: box) else {
            return fail("Tako couldn't set up a browser that is kept apart from this Mac, so it stays closed.")
        }
        // Its agent ended meanwhile.
        guard self.box == box else { return false }
        let nonce = CloudPageGuard.newNonce(), address = CloudPageGuard.address(nonce: nonce)
        let tile = CloudTile(model: surface.model, size: surface.pageArea, scale: surface.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        tile.onLost = { [weak self, weak tile] problem in
            guard let self, let tile, self.tile === tile else { return }
            self.lost(problem)
        }
        tile.onCrash = { [weak self] in self?.stop = .text(byGuard: $0) }
        tile.onRefusedDownload = { [weak self] in self?.refused($0) }
        // To show, and to know it by when it is left; Chromium gets the text.
        surface.model.url = URL(string: address)
        self.tile = tile
        surface.showPage()
        if let problem = await CloudChromium.shared.open(tile, at: address, proxyPort: proxyPort) { return drop(tile, problem) }
        let pageGuard = CloudPageGuard { [weak self, weak tile] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let tile, self.tile === tile else { return }
                    CloudChromium.shared.letGo(tile)
                }
            }
        }
        guard let port = await CloudChromium.shared.devToolsPort(), let browser = await DevToolsSocket.browserAddress(port: port),
              let tab = await pageGuard.adopt(nonce: nonce, tag: tag, browser: browser) else {
            pageGuard.close()
            return drop(tile, "Chromium didn't open the page in time. Reload to try again.")
        }
        // Closed while it opened.
        guard self.tile === tile, surface.isLive else {
            pageGuard.close()
            return false
        }
        self.pageGuard = pageGuard
        self.tab = tab
        tile.stored = { [weak pageGuard] in await pageGuard?.stored() ?? [:] }
        surface.refreshPane()
        if let wanted { surface.model.load(wanted) }
        return true
    }

    private func fail(_ text: String) -> Bool {
        problem = text
        surface?.refreshPane()
        return false
    }

    /// Opening `tile` failed. When it was closed meanwhile, that isn't worth saying.
    private func drop(_ tile: CloudTile, _ text: String) -> Bool {
        guard self.tile === tile else { return false }
        surface?.goDormant()
        return fail(text)
    }

    /// Why it went by itself, until its agent was told: that one's next call opens it again.
    @ObservationIgnored private var untold: String?
    func takeUntold() -> String? { defer { untold = nil }; return untold }

    private func lost(_ text: String) {
        surface?.goDormant()
        waitsForReload = true
        untold = text
        _ = fail(text)
        onNote?(text)
    }

    static let signInsEnded = "No agent with a browser runs on its cloud box any more, so Tako closed the page. What was signed in to there is gone."

    /// The profile goes, and a page can't stay without it.
    func signInsEnded() {
        box = nil
        lost(Self.signInsEnded)
    }

    /// The page went: closed to save memory, or its session did. It reopens where it was.
    func closed() {
        if let url = surface?.model.url, tab != nil { wanted = Self.isOwn(url) ? nil : url }
        tab = nil
        pageGuard?.close()
        pageGuard = nil
        tile?.close()
        tile = nil
    }

    // MARK: - Downloads

    private func refused(_ name: String) {
        refusedDownloads = refusedDownloads.suffix(9) + [(name, Date())]
        onNote?("Refused the download \(name): cloud agents' browsers don't save files on this Mac")
    }

    func refusedDownloads(since: Date) -> [String] { refusedDownloads.filter { $0.at >= since }.map(\.name) }
}
