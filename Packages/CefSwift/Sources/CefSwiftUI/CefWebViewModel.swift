import AppKit
import CefKit
import Observation

/// An observable view model driving a single ``CefWebView``.
///
/// `CefWebViewModel` is the SwiftUI-facing state container for one CEF browser. It acts as the
/// `CefBrowserDelegate` of its browser, mirroring navigation state (`title`, `isLoading`,
/// `estimatedProgress`, `canGoBack`, `canGoForward`, `faviconURL`) into `@Observable`
/// properties so SwiftUI views update automatically.
///
/// Setting ``url`` navigates the browser; the browser's own address changes are reflected back
/// into ``url`` without re-triggering navigation.
///
/// ```swift
/// @State private var model = CefWebViewModel(url: URL(string: "https://example.com")!)
///
/// var body: some View {
///     VStack {
///         Text(model.title)
///         CefWebView(model: model)
///     }
/// }
/// ```
@Observable @MainActor
public final class CefWebViewModel {

    // MARK: State

    /// The current URL. Assigning a new value navigates the browser.
    ///
    /// When the browser itself navigates (link click, redirect, …) this property is updated to
    /// the new address without issuing another load.
    public var url: URL? {
        didSet {
            // Feedback-loop guard: don't navigate when the change originated from the
            // browser's own address-change notification, and skip no-op assignments.
            guard !isApplyingBrowserURL, let url, url != oldValue else { return }
            control?.load(url)
        }
    }

    /// The current page title.
    public private(set) var title: String = ""

    /// Whether the browser is currently loading.
    public private(set) var isLoading: Bool = false

    /// Tako patch: how the latest load ended, for callers that report it. Not observed, so views
    /// aren't redrawn for it.
    @ObservationIgnored public private(set) var lastLoad: CefFinishedLoad?
    /// Tako patch: Chromium's error page is shown. Chromium tells no address for it, so ``url`` may still be
    /// the page's before it, and loading that one, or trying the same again, is no load of what is shown.
    @ObservationIgnored public private(set) var showsError = false
    /// The load under way failed; what finishes next is only Chromium's error page for it.
    @ObservationIgnored private var showsErrorPage = false

    /// An estimate of the current load's progress, from 0.0 to 1.0.
    public private(set) var estimatedProgress: Double = 0

    /// Whether the browser can navigate back in its history.
    public private(set) var canGoBack: Bool = false

    /// Whether the browser can navigate forward in its history.
    public private(set) var canGoForward: Bool = false

    /// The URL of the page's favicon, if one has been reported.
    public private(set) var faviconURL: URL?

    /// Tako patch: why the page's renderer process went away, until the next load starts.
    public private(set) var terminated: CefTerminationReason?

    /// The underlying CEF browser, available once the hosting view has created it.
    public private(set) var browser: CefBrowser?

    /// Tako patch: a browser in another process, which this model drives and whoever carries its news
    /// keeps up to date with ``mirror(_:)``. Unset when that browser is gone.
    @ObservationIgnored public weak var remote: (any CefBrowserControl)?

    /// Tako patch: the browser commands go to, wherever it lives.
    public var control: (any CefBrowserControl)? { browser ?? remote }

    /// Options used when the browser is created. Changes after creation have no effect.
    public var options: CefBrowserOptions

    // MARK: Pluggable hooks (all optional)

    /// Called for every JavaScript console message emitted by the page.
    public var onConsoleMessage: ((String) -> Void)?

    /// Called when the page requests a popup (e.g. `window.open`). Return a
    /// `CefPopupDecision` (`.allow`, `.block`, or `.openInSameBrowser`).
    /// When `nil`, popups are allowed.
    ///
    /// - Note: Prefer ``onWindowOpen``, which carries the full request
    ///   (disposition, user gesture, popup features) and is OSR-safe by default.
    public var onPopupRequest: ((URL?) -> CefPopupDecision)?

    /// Called when the page tries to open a link/popup/new window, Electron
    /// `setWindowOpenHandler`-style. Return a ``CefWindowOpenAction``.
    ///
    /// When `nil`, CefSwift applies its safe default policy
    /// (``CefWindowOpenPolicy/defaultAction(for:)``): the target loads in the
    /// current browser — an OSR browser is never given an unsafe native popup.
    public var onWindowOpen: ((CefWindowOpenRequest) -> CefWindowOpenAction)?

    /// Called when a download is about to begin; return a
    /// `CefDownloadDecision`. When `nil`, downloads are saved to
    /// `~/Downloads/<suggested name>`.
    public var onDownloadDecision: ((CefDownload, _ suggestedName: String) -> CefDownloadDecision)?

    /// Called whenever a download's progress or state changes (including the
    /// final completed/canceled update).
    public var onDownloadProgress: ((CefDownload) -> Void)?

    /// Called just before a page context menu is shown. Mutate `menu` to add,
    /// remove, or replace items (CEF's standard Back/Forward/Reload/Copy/Paste/
    /// View Source/etc. are already present). When `nil`, the default menu is
    /// shown unchanged.
    public var onConfigureContextMenu: ((CefMenuModel, CefContextMenuParams) -> Void)?

    /// Called when a context-menu command is selected. Return `true` if you
    /// handled a custom (user-range) command; `false` lets CEF run its built-in
    /// command (navigate, clipboard, view-source, …). When `nil`, all commands
    /// fall through to CEF.
    public var onContextMenuCommand: ((Int, CefContextMenuParams) -> Bool)?

    /// Tako patch: whether a frame may go to an address (typed, linked, scripted or redirected).
    /// When `nil`, it may.
    public var onNavigationDecision: ((URL?) -> CefNavigationDecision)?

    /// Tako patch: answers a page's alert, confirm or prompt instead of showing it. When `nil`,
    /// the system's dialog is shown.
    public var onJSDialog: ((CefJSDialog) -> (success: Bool, input: String?))?

    /// Tako patch: whether file inputs open the system's file chooser.
    public var showsFileDialogs = true

    /// Set while mirroring a browser-reported address change into ``url``,
    /// so the `didSet` observer doesn't navigate again.
    @ObservationIgnored private var isApplyingBrowserURL = false

    // MARK: Lifecycle

    /// Creates a view model, optionally with an initial URL and browser options.
    /// - Parameters:
    ///   - url: The URL to load once a browser is created.
    ///   - options: Creation-time browser options (runtime style, background color).
    public init(url: URL? = nil, options: CefBrowserOptions = .init()) {
        self.url = url
        self.options = options
    }

    /// Adopts a freshly created browser. Called by the hosting view.
    func attach(_ browser: CefBrowser) {
        self.browser = browser
        browser.delegate = self
        // Seed mirrored state from the browser's current values.
        title = browser.title
        isLoading = browser.isLoading
        canGoBack = browser.canGoBack
        canGoForward = browser.canGoForward
        if let browserURL = browser.url {
            isApplyingBrowserURL = true
            url = browserURL
            isApplyingBrowserURL = false
        }
    }

    /// Disowns the current browser (closing is the hosting view's responsibility).
    func detach() {
        if browser?.delegate === self {
            browser?.delegate = nil
        }
        browser = nil
    }

    // MARK: Commands

    /// Navigates to `url` (equivalent to assigning ``url``, but for an error page: see ``showsError``).
    public func load(_ url: URL) {
        guard showsError, url == self.url else { self.url = url; return }
        control?.load(url)
    }

    /// Navigates back in history.
    public func goBack() { control?.goBack() }

    /// Navigates forward in history.
    public func goForward() { control?.goForward() }

    /// Reloads the current page.
    public func reload() { control?.reload() }

    /// Stops the current load.
    public func stopLoading() { control?.stopLoading() }

    /// Executes JavaScript in the page's main frame.
    /// - Parameter script: The JavaScript source to evaluate.
    public func executeJavaScript(_ script: String) {
        browser?.executeJavaScript(script)
    }
}

// MARK: - CefBrowserDelegate

extension CefWebViewModel: CefBrowserDelegate {

    public func browser(_ b: CefBrowser, didChangeTitle title: String) {
        self.title = title
    }

    public func browser(_ b: CefBrowser, didChangeURL url: URL?) {
        isApplyingBrowserURL = true
        self.url = url
        isApplyingBrowserURL = false
    }

    public func browser(
        _ b: CefBrowser,
        didChangeLoading isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool
    ) {
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        if isLoading {
            showsErrorPage = false
            terminated = nil
        } else {
            estimatedProgress = 1
        }
    }

    public func browser(_ b: CefBrowser, didFailLoad code: Int, errorText: String, failedURL: String) {
        // An aborted load gives way to another one and has no error page of its own.
        if code != CefFinishedLoad.aborted { showsErrorPage = true }
        record(url: failedURL, httpStatus: nil, errorCode: code, error: errorText.isEmpty ? "error \(code)" : errorText)
    }

    public func browser(_ b: CefBrowser, didFinishLoad url: String, httpStatus: Int) {
        guard !showsErrorPage else { return }
        record(url: url, httpStatus: httpStatus > 0 ? httpStatus : nil, errorCode: nil, error: nil)
    }

    private func record(url: String, httpStatus: Int?, errorCode: Int?, error: String?) {
        // An aborted one leaves what was there.
        if errorCode != CefFinishedLoad.aborted { showsError = errorCode != nil }
        lastLoad = CefFinishedLoad(number: (lastLoad?.number ?? 0) + 1, url: url, httpStatus: httpStatus, errorCode: errorCode, error: error)
    }

    public func browser(_ b: CefBrowser, didChangeProgress progress: Double) {
        estimatedProgress = progress
    }

    public func browser(_ b: CefBrowser, didChangeFavicon urls: [URL]) {
        faviconURL = urls.first
    }

    public func browser(_ b: CefBrowser, requestsPopupFor url: URL?) -> CefPopupDecision {
        onPopupRequest?(url) ?? .allow
    }

    public func browser(_ b: CefBrowser, decideWindowOpenFor request: CefWindowOpenRequest) -> CefWindowOpenAction {
        if let onWindowOpen {
            return CefWindowOpenPolicy.resolve(onWindowOpen(request), for: request)
        }
        // If only the legacy popup hook is set, bridge it; otherwise apply the
        // safe default policy (OSR never gets a native popup).
        if let onPopupRequest {
            return CefWindowOpenPolicy.action(for: onPopupRequest(request.targetURL), request: request)
        }
        return CefWindowOpenPolicy.defaultAction(for: request)
    }

    public func browser(_ b: CefBrowser, renderProcessDidTerminate reason: CefTerminationReason, errorCode: Int) {
        terminated = reason
    }

    public func browserDidClose(_ b: CefBrowser) {
        detach()
        isLoading = false
        canGoBack = false
        canGoForward = false
    }

    public var wantsConsoleMessages: Bool { onConsoleMessage != nil }

    public func browser(
        _ b: CefBrowser,
        didReceiveConsoleMessage message: String,
        level: CefLogSeverity,
        source: String,
        line: Int
    ) {
        onConsoleMessage?(message)
    }

    public func browser(
        _ b: CefBrowser,
        decidePolicyForDownload download: CefDownload,
        suggestedName: String
    ) -> CefDownloadDecision {
        onDownloadDecision?(download, suggestedName) ?? .allow(destination: nil)
    }

    public func browser(_ b: CefBrowser, decidePolicyForNavigation url: URL?, isRedirect: Bool, userGesture: Bool) -> CefNavigationDecision {
        onNavigationDecision?(url) ?? .allow
    }

    public func browser(_ b: CefBrowser, runJSDialog dialog: CefJSDialog, callback: CefJSDialogCallback) -> Bool {
        guard let answer = onJSDialog?(dialog) else { return false }
        callback.continue(success: answer.success, userInput: answer.input)
        return true
    }

    public func browser(_ b: CefBrowser, runBeforeUnloadDialog message: String, isReload: Bool, callback: CefJSDialogCallback) -> Bool {
        guard onJSDialog != nil else { return false }
        callback.continue(success: true)
        return true
    }

    public func browserMayShowFileDialog(_ b: CefBrowser) -> Bool { showsFileDialogs }

    public func browser(_ b: CefBrowser, downloadDidProgress download: CefDownload) {
        onDownloadProgress?(download)
    }

    public func browser(_ b: CefBrowser, configureContextMenu menu: CefMenuModel, params: CefContextMenuParams) {
        onConfigureContextMenu?(menu, params)
    }

    public func browser(_ b: CefBrowser, contextMenuCommand commandID: Int, params: CefContextMenuParams) -> Bool {
        onContextMenuCommand?(commandID, params) ?? false
    }
}

// MARK: - A browser in another process (Tako patch)

/// What a page shows, as told from another process.
public struct CefPageState: Codable, Equatable, Sendable {
    public var url: String?
    public var title = ""
    public var isLoading = false
    public var canGoBack = false
    public var canGoForward = false
    public var progress = 0.0

    public init() {}
}

extension CefWebViewModel {
    /// Takes on what the remote browser shows. Only what changed is set, so views aren't redrawn for the rest.
    public func mirror(_ state: CefPageState) {
        if state.isLoading, !isLoading { terminated = nil }
        if title != state.title { title = state.title }
        if isLoading != state.isLoading { isLoading = state.isLoading }
        if canGoBack != state.canGoBack { canGoBack = state.canGoBack }
        if canGoForward != state.canGoForward { canGoForward = state.canGoForward }
        if estimatedProgress != state.progress { estimatedProgress = state.progress }
        let address = state.url.flatMap { URL(string: $0) }
        guard let address, address != url else { return }
        isApplyingBrowserURL = true
        url = address
        isApplyingBrowserURL = false
    }

    /// A load of the remote browser's main frame ended.
    public func mirrorLoad(url: String, httpStatus: Int?, errorCode: Int?, error: String?) {
        record(url: url, httpStatus: httpStatus, errorCode: errorCode, error: error)
    }

    /// The remote page's renderer process went away.
    public func mirrorTermination() { terminated = .crashed }

    /// The remote browser is gone; the address stays, so it can be opened again.
    public func mirrorClosed() {
        remote = nil
        var state = CefPageState()
        state.title = title
        mirror(state)
    }
}

/// Tako patch: one finished or failed load of the main frame.
public struct CefFinishedLoad: Equatable, Sendable {
    /// Chromium's ERR_ABORTED: stopped, replaced by another load, or turned into a download.
    public static let aborted = -3

    /// Counts a view's loads, so a caller can tell a new one from the one before.
    public let number: Int
    public let url: String
    /// Nil for pages without one, such as files.
    public let httpStatus: Int?
    public let errorCode: Int?
    /// Chromium's name for the failure, e.g. "ERR_CONNECTION_REFUSED".
    public let error: String?
}
