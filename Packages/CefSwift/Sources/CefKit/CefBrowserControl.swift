import CCef
import Foundation

/// Tako patch: what a view and its model ask of a browser. A ``CefBrowser`` does it; one that lives
/// in another process is told (Tako's cloud browsers).
@MainActor
public protocol CefBrowserControl: AnyObject {
    // Navigation
    func load(_ url: URL)
    func goBack()
    func goForward()
    func reload(ignoreCache: Bool)
    func stopLoading()
    func find(_ text: String, forward: Bool, matchCase: Bool)
    var zoomLevel: Double { get set }

    // Pointer and keys
    func sendMouseMove(to point: CGPoint, modifiers: UInt32, leaving: Bool)
    func sendMouseDown(at point: CGPoint, button: CefMouseButton, clickCount: Int, modifiers: UInt32)
    func sendMouseUp(at point: CGPoint, button: CefMouseButton, clickCount: Int, modifiers: UInt32)
    func sendMouseWheel(at point: CGPoint, deltaX: CGFloat, deltaY: CGFloat, modifiers: UInt32)
    func sendKeyEvent(_ event: cef_key_event_t)
    func sendKeyDown(_ event: cef_key_event_t, commands: [String])
    func setFocus(_ focused: Bool)

    // The view it shows in
    func wasResized()
    func notifyScreenInfoChanged()
    func invalidate()

    // Input methods
    func imeSetComposition(text: String, selectionRange: NSRange, replacementRange: NSRange?)
    func imeCommitText(_ text: String, replacementRange: NSRange?)
    func imeFinishComposing(keepSelection: Bool)
    func imeCancelComposition()

    // Editing
    func copySelection()
    func cutSelection()
    func paste()
    func pasteAndMatchStyle()
    func deleteSelection()
    func selectAll()
    func undo()
    func redo()
}

extension CefBrowserControl {
    public func reload() { reload(ignoreCache: false) }
    public func sendMouseMove(to point: CGPoint, modifiers: UInt32) { sendMouseMove(to: point, modifiers: modifiers, leaving: false) }
}

extension CefBrowser: CefBrowserControl {}
