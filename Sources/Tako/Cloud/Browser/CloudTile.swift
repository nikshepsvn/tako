import AppKit
import CCef
import CefSwiftUI
import SwiftUI

/// One page in the cloud browsers' process, as Tako has it: passes what the user does in its tile on
/// to it, and shows what comes back.
@MainActor
final class CloudTile: CefBrowserControl {
    /// How long after an agent's last call its page still runs as if it were seen.
    static let usedFor: TimeInterval = 60
    /// A page's menu comes up only this soon after the user's own click: an agent can right-click too.
    static let menuAfterClick: TimeInterval = 2

    let model: CefWebViewModel
    /// Where and how large the page shows.
    private(set) var frame: BrowserWire.Frame
    private(set) var isClosed = false
    /// The page is gone and nobody here closed it, with why.
    var onLost: ((String) -> Void)?
    var onCrash: ((_ byGuard: Bool) -> Void)?
    var onRefusedDownload: ((String) -> Void)?
    /// What its sites store, by site, once there is a guard to ask.
    var stored: (() async -> [String: UInt64])?

    private weak var view: CefMetalHostView?
    private var send: ((BrowserWire.Command) -> Void)?
    private var isShown = false
    private(set) var usedUntil = Date.distantPast
    private var toldAttention: (Bool, Bool) = (false, true)
    private var zoom = 0.0
    private var menuClickAt = Date.distantPast

    init(model: CefWebViewModel, size: CGSize, scale: CGFloat) {
        self.model = model
        frame = BrowserWire.Frame()
        (frame.width, frame.height, frame.scale) = (max(1, size.width), max(1, size.height), scale)
    }

    // MARK: - Its life

    func connect(_ send: @escaping (BrowserWire.Command) -> Void) { self.send = send }

    /// The process was told to open it.
    func opened() {
        model.remote = self
        toldAttention = (false, true)
        noteUse()
        // The user may have clicked into the tile before there was a page.
        if let view, view.window?.firstResponder === view { setFocus(true) }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        send?(.close)
        send = nil
        model.mirrorClosed()
    }

    func lost(_ problem: String) {
        guard !isClosed else { return }
        isClosed = true
        send = nil
        model.mirrorClosed()
        onLost?(problem)
    }

    // MARK: - Attention

    /// Whether anybody can see it.
    func setShown(_ shown: Bool) {
        isShown = shown
        attend()
    }

    /// An agent is about to do something in it.
    func noteUse() {
        usedUntil = Date().addingTimeInterval(Self.usedFor)
        attend()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.usedFor + 0.5) { [weak self] in self?.attend() }
    }

    /// Whether the page has to run.
    var isNeeded: Bool { isShown || usedUntil > Date() }

    private func attend() {
        let now = (isShown, usedUntil > Date())
        guard send != nil, now != toldAttention else { return }
        toldAttention = now
        send?(.attention(isShown: now.0, isUsed: now.1))
    }

    // MARK: - What comes back

    func attach(_ view: CefMetalHostView) {
        self.view = view
        wasResized()
        invalidate()
    }

    func show(_ surface: IOSurfaceRef, part: UInt32) {
        let size = CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
        view?.osrDidPaint(.accelerated(surface: surface, size: size), element: part == BrowserWire.Part.dropdown ? .popup : .view)
    }

    func received(_ event: BrowserWire.Event) {
        switch event {
        case .ready, .alive, .failed, .closed: break
        case .state(let state, let zoom):
            self.zoom = zoom
            model.mirror(state)
        case .loaded(let url, let status, let code, let error): model.mirrorLoad(url: url, httpStatus: status, errorCode: code, error: error)
        case .crashed(let byGuard):
            onCrash?(byGuard)
            model.mirrorTermination()
        case .refusedDownload(let name): onRefusedDownload?(name)
        case .cursor(let cursor): view?.osrDidChangeCursor(cursor.type)
        case .dropdown(let box):
            if let box { view?.osrPopupDidResize(box.rect) }
            view?.osrPopupDidChangeVisibility(box != nil)
        case .composing(let range, let characters):
            view?.osrImeCompositionRangeChanged(selectedRange: range.range, characterBounds: characters.map(\.rect))
        case .selection(let range): view?.osrTextSelectionChanged(selectedText: "", selectedRange: range.range)
        case .menu(let items, let x, let y): showMenu(items, at: CGPoint(x: x, y: y))
        }
    }

    private func showMenu(_ items: [CefMenuItem], at point: CGPoint) {
        guard let view, view.window != nil, Date().timeIntervalSince(menuClickAt) < Self.menuAfterClick else {
            send?(.chose(nil))
            return
        }
        menuClickAt = .distantPast
        // The menu waits for the user; what else came with this message is dealt with first.
        DispatchQueue.main.async { [weak self, weak view] in
            let chosen = view?.showContextMenu(items, at: point)
            self?.send?(.chose(chosen))
        }
    }

    // MARK: - CefBrowserControl

    func load(_ url: URL) { send?(.load(url.absoluteString)) }
    func goBack() { send?(.back) }
    func goForward() { send?(.forward) }
    func reload(ignoreCache: Bool) { send?(.reload(fresh: ignoreCache)) }
    func stopLoading() { send?(.stop) }
    func find(_ text: String, forward: Bool, matchCase: Bool) { send?(.find(text, forward: forward)) }
    var zoomLevel: Double {
        get { zoom }
        set {
            zoom = newValue
            send?(.zoom(newValue))
        }
    }

    func sendMouseMove(to point: CGPoint, modifiers: UInt32, leaving: Bool) { send?(.move(x: point.x, y: point.y, modifiers: modifiers, leaving: leaving)) }
    func sendMouseDown(at point: CGPoint, button: CefMouseButton, clickCount: Int, modifiers: UInt32) {
        if button == .right || modifiers & UInt32(EVENTFLAG_CONTROL_DOWN.rawValue) != 0 { menuClickAt = Date() }
        // The tile may have moved on the screen, which nobody tells it.
        wasResized()
        send?(.button(BrowserWire.Button(button), isDown: true, x: point.x, y: point.y, clicks: clickCount, modifiers: modifiers))
    }
    func sendMouseUp(at point: CGPoint, button: CefMouseButton, clickCount: Int, modifiers: UInt32) {
        send?(.button(BrowserWire.Button(button), isDown: false, x: point.x, y: point.y, clicks: clickCount, modifiers: modifiers))
    }
    func sendMouseWheel(at point: CGPoint, deltaX: CGFloat, deltaY: CGFloat, modifiers: UInt32) {
        send?(.wheel(x: point.x, y: point.y, dx: deltaX, dy: deltaY, modifiers: modifiers))
    }
    func sendKeyEvent(_ event: cef_key_event_t) { sendKeyDown(event, commands: []) }
    func sendKeyDown(_ event: cef_key_event_t, commands: [String]) {
        let kind: BrowserWire.Key.Kind = event.type == KEYEVENT_KEYUP ? .up : event.type == KEYEVENT_CHAR ? .character : .down
        send?(.key(.init(kind: kind, modifiers: event.modifiers, windowsCode: event.windows_key_code, nativeCode: event.native_key_code,
                         character: event.character, plainCharacter: event.unmodified_character, commands: commands)))
    }
    func setFocus(_ focused: Bool) { send?(.focus(focused)) }

    func wasResized() {
        // A view that wasn't laid out yet has no size, and the page keeps the one it has.
        guard let view, view.window != nil, view.bounds.width >= 1, view.bounds.height >= 1 else { return }
        let info = view.osrViewInfo
        let new = BrowserWire.Frame(width: info.sizeDIP.width, height: info.sizeDIP.height, scale: info.deviceScaleFactor,
                                    screenX: info.screenOriginDIP.x, screenY: info.screenOriginDIP.y,
                                    screenWidth: info.screenRectDIP.width, screenHeight: info.screenRectDIP.height)
        guard new != frame else { return }
        frame = new
        send?(.frame(new))
    }
    func notifyScreenInfoChanged() { wasResized() }
    func invalidate() { send?(.repaint) }

    func imeSetComposition(text: String, selectionRange: NSRange, replacementRange: NSRange?) {
        send?(.compose(text, selection: .init(selectionRange), replacing: replacementRange.map(BrowserWire.Span.init)))
    }
    func imeCommitText(_ text: String, replacementRange: NSRange?) { send?(.commit(text, replacing: replacementRange.map(BrowserWire.Span.init))) }
    func imeFinishComposing(keepSelection: Bool) { send?(.finishComposing(keepSelection: keepSelection)) }
    func imeCancelComposition() { send?(.cancelComposing) }

    func copySelection() { send?(.edit(.copy)) }
    func cutSelection() { send?(.edit(.cut)) }
    func paste() { send?(.edit(.paste)) }
    func pasteAndMatchStyle() { send?(.edit(.pastePlain)) }
    func deleteSelection() { send?(.edit(.delete)) }
    func selectAll() { send?(.edit(.selectAll)) }
    func undo() { send?(.edit(.undo)) }
    func redo() { send?(.edit(.redo)) }
}

/// The page in its tile.
struct CloudTileView: NSViewRepresentable {
    let tile: CloudTile

    func makeNSView(context: Context) -> CefMetalHostView {
        let view = CefMetalHostView(remote: tile)
        tile.attach(view)
        return view
    }

    func updateNSView(_ view: CefMetalHostView, context: Context) {}

    static func dismantleNSView(_ view: CefMetalHostView, coordinator: ()) { view.tearDown() }
}

extension BrowserWire.Button {
    init(_ button: CefMouseButton) { self = button == .left ? .left : button == .right ? .right : .middle }
}

extension BrowserWire.Box {
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

extension BrowserWire.Cursor {
    var type: CefCursorType {
        switch self {
        case .pointer: .pointer
        case .hand: .hand
        case .text: .iBeam
        case .crosshair: .crosshair
        case .wait: .wait
        case .help: .help
        case .move: .move
        case .notAllowed: .notAllowed
        case .grab: .grab
        case .grabbing: .grabbing
        case .columns: .columnResize
        case .rows: .rowResize
        case .leftRight: .eastWestResize
        case .upDown: .northSouthResize
        case .zoomIn: .zoomIn
        case .zoomOut: .zoomOut
        case .none: .none
        case .other: .other
        }
    }
}
