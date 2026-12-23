import AppKit
import CefSwiftUI
import Observation
import SwiftUI

/// A browser session's tile content: the address bar and its own Chromium page. Every browser
/// shares one profile, so logins carry across them.
@MainActor
final class BrowserSurfaceView: NSView, SessionSurface {
    weak var events: TerminalSurfaceEvents?
    let model: CefWebViewModel
    /// The session's label: tags the page so agents' tools can tell browsers apart.
    var label: String {
        didSet {
            host?.rootView = pane()
            mark()
        }
    }
    private let store: SessionStore
    /// Set for a cloud agent's browser, which opens only behind its fence.
    let cloudPage: CloudBrowserPage?
    private var isOccluded = false
    /// Chromium and this page start only once the tile is on screen or an agent asks for it,
    /// so restored browsers nobody is looking at cost nothing.
    private(set) var isLive = false
    /// Called with the page's address and title as they change, to persist and show them.
    var onNavigate: ((URL?, String) -> Void)?
    /// Called when the page's process is gone, with what to say about it.
    var onStop: ((BrowserStop) -> Void)?
    private var wasStopped = false
    private var host: NSHostingView<BrowserPane>?
    private var destroyed = false
    private var lastSearch = ""

    init(url: URL?, label: String, store: SessionStore, cloudPage: CloudBrowserPage? = nil) {
        self.model = CefWebViewModel(url: cloudPage == nil ? url ?? URL(string: "about:blank") : URL(string: "about:blank"))
        self.cloudPage = cloudPage
        self.label = label
        self.store = store
        super.init(frame: NSRect(origin: .zero, size: Self.defaultSize))
        let pane = NSHostingView(rootView: pane())
        pane.sizingOptions = []
        pane.autoresizingMask = [.width, .height]
        pane.frame = bounds
        addSubview(pane)
        host = pane
        cloudPage?.attach(self)
        observeModel()
    }

    private func pane() -> BrowserPane {
        BrowserPane(browser: AgentBrowser.shared, model: model, label: label, store: store, isLive: isLive, cloudPage: cloudPage)
    }

    func refreshPane() { host?.rootView = pane() }

    /// Last time the user could see it or an agent used it; hidden browsers idle past a limit sleep.
    /// Counted from when it was hidden: one looked at for an hour, half a form filled in, isn't idle
    /// the moment another tile covers it.
    private(set) var lastUsedAt = Date()

    func noteUse() { lastUsedAt = Date() }

    /// Hidden and nobody's: SwiftUI drops the Chromium view, which closes the page and its
    /// renderer. The address stays on the model, so goLive reopens it where it was.
    func goDormant() {
        guard isLive, !destroyed else { return }
        isLive = false
        cloudPage?.closed()
        host?.rootView = pane()
    }

    /// A hidden tile that was never on screen has no size, and laying it out would give its page
    /// none either: in a 0×0 page nothing is ever in view, so no click can land. Off screen the
    /// page keeps the size it had; on screen it follows its tile as before.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(Self.pageSize(newSize, current: frame.size, offScreen: isOffScreen))
    }

    /// What is left for the page under the bar.
    var pageArea: CGSize { CGSize(width: bounds.width, height: max(1, bounds.height - BrowserPane.barHeight)) }

    static let defaultSize = NSSize(width: 800, height: 600)

    static func pageSize(_ proposed: NSSize, current: NSSize, offScreen: Bool) -> NSSize {
        guard offScreen, proposed.width < 1 || proposed.height < 1 else { return proposed }
        return current.width < 1 || current.height < 1 ? defaultSize : current
    }

    /// Loads `page` and says how it went: when the load ends, or after `limit` seconds.
    func open(_ page: URL, limit: TimeInterval = 5, done: @escaping (BrowserLoad) -> Void) {
        let request = BrowserLoad.Request(page: page.absoluteString, shown: model.url?.absoluteString, after: model.lastLoad?.number ?? 0)
        // The model skips a load of the address it already shows, which after an edit is stale.
        // On an error page a reload would try the failed one again.
        if model.url == page, !model.showsError { model.reload() } else { model.load(page) }
        waitForLoad(request, deadline: Date().addingTimeInterval(limit), done: done)
    }

    private func waitForLoad(_ request: BrowserLoad.Request, deadline: Date, done: @escaping (BrowserLoad) -> Void) {
        let answered = model.lastLoad.map { request.isAnswered(number: $0.number, url: $0.url, aborted: $0.errorCode == CefFinishedLoad.aborted) } ?? false
        guard answered || destroyed || Date() >= deadline else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
                MainActor.assumeIsolated { waitForLoad(request, deadline: deadline, done: done) }
            }
            return
        }
        // The title follows the page's end by a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            MainActor.assumeIsolated { done(outcome(of: request)) }
        }
    }

    private func outcome(of request: BrowserLoad.Request) -> BrowserLoad {
        let load = model.lastLoad.flatMap { $0.number > request.after ? $0 : nil }
        return BrowserLoad(address: load?.url ?? request.page, title: model.title, ended: load != nil && !destroyed,
                           error: load?.error, status: load?.httpStatus)
    }

    /// Off screen: not in a window, or its tile is hidden.
    var isOffScreen: Bool { window == nil || isHiddenOrHasHiddenAncestor }

    /// Starts Chromium if needed and creates the page, even while the tile is hidden (an agent
    /// can use a browser nobody is looking at).
    func goLive() {
        noteUse()
        guard !isLive, !destroyed else { return }
        if let cloudPage {
            Task { await cloudPage.open() }
            return
        }
        AgentBrowser.shared.start()
        showPage()
    }

    /// Creates the page. A cloud agent's browser comes here once its fence is up.
    func showPage() {
        guard !isLive, !destroyed else { return }
        isLive = true
        host?.rootView = pane()
        showOrHide()
        // Chromium creates the page once its view is laid out in a window; hidden tiles don't
        // lay out on their own.
        if window != nil { host?.layoutSubtreeIfNeeded() }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        showOrHide()
        // Taken off its window, which hides it too.
        guard window != nil else { return noteUse() }
        if isLive {
            host?.layoutSubtreeIfNeeded()
        } else if !isHiddenOrHasHiddenAncestor {
            wasShown()
        }
    }

    /// Sent when this view or an ancestor (its tile) is unhidden: the user is now looking at it.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        showOrHide()
        if window != nil, !isHiddenOrHasHiddenAncestor { wasShown() }
    }

    private func wasShown() { if cloudPage?.waitsForReload != true { goLive() } }

    override func viewDidHide() {
        super.viewDidHide()
        noteUse()
        showOrHide()
    }

    /// A cloud agent's page paints only while somebody can see it.
    private func showOrHide() { cloudPage?.tile?.setShown(!isOffScreen && !isOccluded) }

    // MARK: Page tag

    /// Agents' tools find "their" page by this tag, so it's set again after every load.
    func mark() {
        // Set for good when it opened (CloudPageGuard).
        guard cloudPage == nil else { return }
        model.executeJavaScript("window.__tako = '\(label)'")
    }

    private func observeModel() {
        withObservationTracking {
            _ = (model.url, model.title, model.isLoading, model.terminated)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.destroyed else { return }
                    self.onNavigate?(self.model.url, self.model.title)
                    if !self.model.isLoading { self.mark() }
                    let isStopped = self.model.terminated != nil
                    if isStopped, !self.wasStopped { self.onStop?(self.cloudPage?.stop ?? .text(byGuard: FloodGuard.shared.stoppedJustNow)) }
                    self.wasStopped = isStopped
                    self.observeModel()
                }
            }
        }
    }

    // MARK: SessionSurface

    func destroy() {
        destroyed = true
        model.browser?.close(force: true)
        // Drop the Chromium view now rather than whenever SwiftUI gets to it, so its page closes
        // with the tile (BrowserJanitor sweeps up any that linger anyway).
        isLive = false
        cloudPage?.closed()
        host?.rootView = pane()
        if cloudPage != nil { CloudBrowsers.shared.browserClosed() }
    }

    /// Typing into a page goes through the agent's browser tools, not the terminal channel.
    func sendText(_ text: String) {}
    func sendReturn() {}
    func pressKey(named raw: String) -> Bool { false }

    func readViewport() -> String {
        [model.title, model.url?.absoluteString ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func readText(lastLines lines: Int) -> String { readViewport() }

    func performBinding(_ action: String) {
        if action.hasPrefix("search:") {
            lastSearch = String(action.dropFirst("search:".count))
            if !lastSearch.isEmpty { model.control?.find(lastSearch, forward: true, matchCase: false) }
        } else if action.hasPrefix("navigate_search:"), !lastSearch.isEmpty {
            model.control?.find(lastSearch, forward: action.hasSuffix("next"), matchCase: false)
        }
    }

    func setOccluded(_ occluded: Bool) {
        isOccluded = occluded
        showOrHide()
    }
}
