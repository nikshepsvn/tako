import AppKit
import CCef
import CCefAppKit
import CefSwiftUI
import IOSurface

/// One page of a cloud agent, painted for Tako: takes Tako's commands, tells what happens, and hands
/// over a picture whenever the page changed. What a page may never do is decided here, beside
/// Chromium, and not over in Tako.
@MainActor
final class HostedPage: CefOSRHost, CefBrowserDelegate {
    /// How often a page's state is passed on at most: a page can change its title without end.
    static let stateInterval: TimeInterval = 0.05

    private let number: Int
    private let pictures: mach_port_t
    private let tell: (BrowserWire.Event) -> Void
    private let closed: () -> Void
    private var browser: CefBrowser?
    /// What Tako asked for before Chromium had made the page, which until then takes nothing: that it is
    /// seen, has the focus, or is closed again. The last of each kind; nil once the page is there.
    private var waiting: [(kind: Int, command: BrowserWire.Command)]? = []
    private var frame: BrowserWire.Frame
    private var isShown = false, isUsed = true
    private var state = CefPageState()
    private var toldState: (CefPageState, zoom: Double)?
    private var selection = NSRange(location: NSNotFound, length: 0), toldSelection: NSRange?
    private var toldAt = Date.distantPast
    private var isTelling = false, isRepainting = false
    private var showsErrorPage = false
    private var menu: CefRunContextMenuCallback?

    init(number: Int, pictures: mach_port_t, frame: BrowserWire.Frame, tell: @escaping (BrowserWire.Event) -> Void, closed: @escaping () -> Void) {
        (self.number, self.pictures, self.frame, self.tell, self.closed) = (number, pictures, frame, tell, closed)
    }

    /// `profile` is prepared: Chromium took its rules. The address stays the text Tako looks for.
    func open(_ address: String, in profile: CefProfile) {
        var options = CefBrowserOptions()
        options.profile = profile
        options.hostDrivesFrames = false
        browser = CefBrowser.createOSRBrowser(initialSize: CGSize(width: frame.width, height: frame.height), scale: frame.scale,
                                              address: address, options: options, host: self, delegate: self)
        // Not in the middle of Chromium's own call.
        browser?.onCreated = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.created() } } }
    }

    private func created() {
        let commands = waiting ?? []
        waiting = nil
        commands.forEach { perform($0.command) }
    }

    private func wait(with command: BrowserWire.Command) {
        let kind: Int
        switch command {
        case .load: kind = 0
        case .zoom: kind = 1
        case .frame: kind = 2
        case .attention: kind = 3
        case .focus: kind = 4
        case .close: kind = 5
        // The mouse and the keys mean a page that can be seen.
        default: return
        }
        waiting?.removeAll { $0.kind == kind }
        waiting?.append((kind, command))
    }

    var isRunning: Bool { isShown || isUsed }

    // MARK: - Tako's commands

    func perform(_ command: BrowserWire.Command) {
        guard waiting == nil else { return wait(with: command) }
        guard let browser else { return }
        switch command {
        case .open, .forget, .areYouThere: break
        case .close: browser.close(force: true)
        case .load(let address): URL(string: address).map { browser.load($0) }
        case .back: browser.goBack()
        case .forward: browser.goForward()
        case .reload(let fresh): browser.reload(ignoreCache: fresh)
        case .stop: browser.stopLoading()
        case .find(let text, let forward): browser.find(text, forward: forward, matchCase: false)
        case .zoom(let level): browser.zoomLevel = min(max(level, -7), 9)
            tellState()
        case .edit(let edit): self.edit(edit, browser)
        case .frame(let frame): show(in: frame, browser)
        case .attention(let isShown, let isUsed): attend(isShown: isShown, isUsed: isUsed)
        case .repaint: browser.invalidate()
        case .focus(let isFocused): browser.setFocus(isFocused)
        case .move(let x, let y, let modifiers, let leaving): browser.sendMouseMove(to: CGPoint(x: x, y: y), modifiers: modifiers, leaving: leaving)
        case .button(let button, let isDown, let x, let y, let clicks, let modifiers):
            let which: CefMouseButton = button == .left ? .left : button == .right ? .right : .middle
            isDown ? browser.sendMouseDown(at: CGPoint(x: x, y: y), button: which, clickCount: clicks, modifiers: modifiers)
                : browser.sendMouseUp(at: CGPoint(x: x, y: y), button: which, clickCount: clicks, modifiers: modifiers)
        case .wheel(let x, let y, let dx, let dy, let modifiers): browser.sendMouseWheel(at: CGPoint(x: x, y: y), deltaX: dx, deltaY: dy, modifiers: modifiers)
        case .key(let key): browser.sendKeyDown(cef_key_event_t(key), commands: key.commands)
        case .compose(let text, let selection, let replacing):
            browser.imeSetComposition(text: text, selectionRange: selection.range, replacementRange: replacing?.range)
        case .commit(let text, let replacing): browser.imeCommitText(text, replacementRange: replacing?.range)
        case .finishComposing(let keepSelection): browser.imeFinishComposing(keepSelection: keepSelection)
        case .cancelComposing: browser.imeCancelComposition()
        case .chose(let command):
            command.map { menu?.select(commandID: $0) } ?? menu?.cancel()
            menu = nil
        }
    }

    private func edit(_ edit: BrowserWire.Edit, _ browser: CefBrowser) {
        switch edit {
        case .copy: browser.copySelection()
        case .cut: browser.cutSelection()
        case .paste: browser.paste()
        case .pastePlain: browser.pasteAndMatchStyle()
        case .delete: browser.deleteSelection()
        case .selectAll: browser.selectAll()
        case .undo: browser.undo()
        case .redo: browser.redo()
        }
    }

    private func show(in frame: BrowserWire.Frame, _ browser: CefBrowser) {
        guard frame != self.frame else { return }
        let old = self.frame
        self.frame = frame
        if (old.scale, old.screenWidth, old.screenHeight) != (frame.scale, frame.screenWidth, frame.screenHeight) { browser.notifyScreenInfoChanged() }
        if (old.scale, old.width, old.height) != (frame.scale, frame.width, frame.height) { browser.wasResized() }
    }

    private func attend(isShown: Bool, isUsed: Bool) {
        let wasRunning = isRunning, wasShown = self.isShown
        (self.isShown, self.isUsed) = (isShown, isUsed)
        if isRunning != wasRunning { browser?.wasHidden(!isRunning) }
        if isShown, !wasShown { browser?.invalidate() }
    }

    // MARK: - What it shows

    var osrViewInfo: CefOSRViewInfo {
        CefOSRViewInfo(sizeDIP: CGSize(width: frame.width, height: frame.height), deviceScaleFactor: frame.scale,
                       screenOriginDIP: CGPoint(x: frame.screenX, y: frame.screenY),
                       screenRectDIP: CGRect(x: 0, y: 0, width: frame.screenWidth, height: frame.screenHeight))
    }

    func osrDidPaint(_ picture: CefOSRFrame, element: CefOSRPaintElement) {
        guard isShown, let surface = Self.surface(of: picture) else { return }
        let part = element == .popup ? BrowserWire.Part.dropdown : BrowserWire.Part.page
        guard surface_port_send(pictures, UInt32(number), part, IOSurfaceCreateMachPort(surface)) != KERN_SUCCESS, !isRepainting else { return }
        // Tako has pictures waiting; the last one must not be the one that was lost.
        isRepainting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.isRepainting = false
            self?.browser?.invalidate()
        }
    }

    /// Without a GPU Chromium paints into memory, which is copied once.
    private static func surface(of picture: CefOSRFrame) -> IOSurfaceRef? {
        switch picture {
        case .accelerated(let surface, _): return surface
        case .cpu(let pixels, let width, let height, _):
            let shape: [IOSurfacePropertyKey: Any] = [.width: width, .height: height, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]
            guard let surface = IOSurface(properties: shape), surface.lock(options: [], seed: nil) == KERN_SUCCESS else { return nil }
            for row in 0..<height { memcpy(surface.baseAddress + row * surface.bytesPerRow, pixels + row * width * 4, width * 4) }
            surface.unlock(options: [], seed: nil)
            return unsafeBitCast(surface, to: IOSurfaceRef.self)
        }
    }

    func osrDidChangeCursor(_ cursor: CefCursorType) { tell(.cursor(BrowserWire.Cursor(cursor))) }

    func osrPopupDidChangeVisibility(_ visible: Bool) { if !visible { tell(.dropdown(nil)) } }
    func osrPopupDidResize(_ rect: CGRect) { tell(.dropdown(BrowserWire.Box(rect))) }

    func osrImeCompositionRangeChanged(selectedRange: NSRange, characterBounds: [CGRect]) {
        // The first is where the list of candidates goes; a page chooses how many there are.
        tell(.composing(BrowserWire.Span(selectedRange), characters: characterBounds.prefix(1).map(BrowserWire.Box.init)))
    }

    func osrTextSelectionChanged(selectedText: String, selectedRange: NSRange) {
        selection = selectedRange
        tellState()
    }

    /// The commands of Chromium's menu that stay on the page. "View source" and "Print" would open a window.
    private static let menuCommands: Set<Int> = Set(([.back, .forward, .reload, .stopLoad, .undo, .redo, .cut, .copy, .paste, .pasteMatchStyle, .delete, .selectAll]
        as [CefContextMenuCommand]).map(\.rawValue))

    func osrRunContextMenu(_ model: CefMenuModel, at viewPoint: CGPoint, callback: CefRunContextMenuCallback) {
        menu?.cancel()
        menu = nil
        let items = CefMenuItem.tidied(CefMenuItem.items(of: model).filter { $0.isSeparator || Self.menuCommands.contains($0.commandID) })
        guard !items.isEmpty else { return callback.cancel() }
        menu = callback
        tell(.menu(items, x: viewPoint.x, y: viewPoint.y))
    }

    // MARK: - State

    private func tellState() {
        guard !isTelling else { return }
        isTelling = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, Self.stateInterval - Date().timeIntervalSince(toldAt))) { [weak self] in self?.tellStateNow() }
    }

    private func tellStateNow() {
        isTelling = false
        toldAt = Date()
        let zoom = browser?.zoomLevel ?? 0
        if toldState?.0 != state || toldState?.zoom != zoom {
            toldState = (state, zoom)
            tell(.state(state, zoom: zoom))
        }
        if toldSelection != selection {
            toldSelection = selection
            tell(.selection(BrowserWire.Span(selection)))
        }
    }

    func browser(_ b: CefBrowser, didChangeTitle title: String) {
        state.title = String(title.prefix(BrowserWire.longestText))
        tellState()
    }

    func browser(_ b: CefBrowser, didChangeURL url: URL?) {
        state.url = url.map { String($0.absoluteString.prefix(BrowserWire.longestAddress)) }
        tellState()
    }

    func browser(_ b: CefBrowser, didChangeLoading isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        (state.isLoading, state.canGoBack, state.canGoForward) = (isLoading, canGoBack, canGoForward)
        if isLoading { showsErrorPage = false } else { state.progress = 1 }
        tellState()
    }

    func browser(_ b: CefBrowser, didChangeProgress progress: Double) {
        state.progress = progress
        tellState()
    }

    func browser(_ b: CefBrowser, didFailLoad code: Int, errorText: String, failedURL: String) {
        // An aborted load gives way to another one and has no error page of its own.
        if code != CefFinishedLoad.aborted {
            showsErrorPage = true
            // Chromium tells no address for it, and the address bar would name the page before.
            if let scheme = URL(string: failedURL)?.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                state.url = String(failedURL.prefix(BrowserWire.longestAddress))
            }
        }
        tellLoad(failedURL, status: nil, code: code, error: errorText.isEmpty ? "error \(code)" : errorText)
    }

    func browser(_ b: CefBrowser, didFinishLoad url: String, httpStatus: Int) {
        guard !showsErrorPage else { return }
        tellLoad(url, status: httpStatus > 0 ? httpStatus : nil, code: nil, error: nil)
    }

    /// The title and address go first: who waits for the load reads them next.
    private func tellLoad(_ url: String, status: Int?, code: Int?, error: String?) {
        tellStateNow()
        tell(.loaded(url: String(url.prefix(BrowserWire.longestAddress)), status: status, code: code, error: error))
    }

    func browser(_ b: CefBrowser, renderProcessDidTerminate reason: CefTerminationReason, errorCode: Int) {
        tellStateNow()
        tell(.crashed(byGuard: FloodGuard.shared.stoppedJustNow))
    }

    func browserDidClose(_ b: CefBrowser) {
        menu?.cancel()
        menu = nil
        browser = nil
        closed()
    }

    // MARK: - What a page may not do

    func browser(_ b: CefBrowser, decidePolicyForNavigation url: URL?, isRedirect: Bool, userGesture: Bool) -> CefNavigationDecision {
        Self.isWeb(url) ? .allow : .cancel
    }

    /// Never the Mac's files or Chromium's own pages.
    static func isWeb(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return true }
        return ["http", "https", "about", "data", "blob"].contains(scheme)
    }

    /// One page, one tile: what would open a window opens here.
    func browser(_ b: CefBrowser, decideWindowOpenFor request: CefWindowOpenRequest) -> CefWindowOpenAction {
        ["http", "https"].contains(request.targetURL?.scheme?.lowercased()) ? .openInCurrentBrowser : .deny
    }

    func browser(_ b: CefBrowser, decidePolicyForDownload download: CefDownload, suggestedName: String) -> CefDownloadDecision {
        tell(.refusedDownload(String(suggestedName.prefix(200))))
        return .deny
    }

    /// Left alone, Chromium asks for the name and password in a window of its own outside the tile. The
    /// page shows what its server answers without them.
    func browser(_ b: CefBrowser, didReceiveAuthChallenge challenge: CefAuthChallenge, callback: CefAuthCallback) -> Bool {
        callback.cancel()
        return true
    }

    /// A dialog would stop the page until somebody clicks. The gate tells the agent it was there.
    func browser(_ b: CefBrowser, runJSDialog dialog: CefJSDialog, callback: CefJSDialogCallback) -> Bool {
        callback.continue(success: dialog.kind != .prompt, userInput: nil)
        return true
    }

    func browser(_ b: CefBrowser, runBeforeUnloadDialog message: String, isReload: Bool, callback: CefJSDialogCallback) -> Bool {
        callback.continue(success: true)
        return true
    }

    func browserMayShowFileDialog(_ b: CefBrowser) -> Bool { false }
    var wantsConsoleMessages: Bool { false }
}

extension cef_key_event_t {
    init(_ key: BrowserWire.Key) {
        self.init()
        size = MemoryLayout<cef_key_event_t>.stride
        type = key.kind == .down ? KEYEVENT_KEYDOWN : key.kind == .up ? KEYEVENT_KEYUP : KEYEVENT_CHAR
        modifiers = key.modifiers
        windows_key_code = key.windowsCode
        native_key_code = key.nativeCode
        character = key.character
        unmodified_character = key.plainCharacter
    }
}

extension BrowserWire.Box {
    init(_ rect: CGRect) { self.init(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height) }
}

extension BrowserWire.Cursor {
    init(_ cursor: CefCursorType) {
        switch cursor {
        case .pointer: self = .pointer
        case .hand: self = .hand
        case .iBeam: self = .text
        case .crosshair: self = .crosshair
        case .wait: self = .wait
        case .help: self = .help
        case .move: self = .move
        case .notAllowed: self = .notAllowed
        case .grab: self = .grab
        case .grabbing: self = .grabbing
        case .columnResize: self = .columns
        case .rowResize: self = .rows
        case .eastWestResize: self = .leftRight
        case .northSouthResize: self = .upDown
        case .zoomIn: self = .zoomIn
        case .zoomOut: self = .zoomOut
        case .none: self = .none
        case .other: self = .other
        }
    }
}
