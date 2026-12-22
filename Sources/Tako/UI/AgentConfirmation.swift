import AppKit
import SwiftUI

/// Something an agent asks Tako itself to do (start a server or an agent, close a terminal), which
/// needs the user's yes. The user didn't open it and may be typing, here or in another app, so it
/// floats over the window without taking the keyboard, and no key means Allow: the next Return
/// belongs to whatever they were writing.
@MainActor
final class AgentConfirmation: NSObject {
    let id = UUID()
    let title: String
    let message: String
    private let alert = NSAlert()
    private(set) var buttons: (allow: NSButton, deny: NSButton)?
    /// False while a press on Allow could still be meant for the question this one replaced.
    fileprivate var takesAllow: () -> Bool = { true }
    private var completion: ((Bool) -> Void)?

    var panel: NSWindow { alert.window }

    /// More than this scrolls inside the alert, so its buttons never leave the screen.
    private static let rows = 12, columns = 44
    private static let scrollSize = NSSize(width: 320, height: 200)

    init(title: String, message: String, offer: SwarmOffer? = nil, buttons names: (allow: String, deny: String)? = nil,
         completion: @escaping (Bool) -> Void) {
        self.title = title
        self.message = message
        self.completion = completion
        super.init()
        let request = RequestDetail(summary: message)
        alert.messageText = title
        var extras = offer.map { [Self.terms($0)] } ?? []
        if request.preview(rows: Self.rows, columns: Self.columns).isWhole {
            alert.informativeText = request.text
        } else {
            extras.append(Self.scrolling(request.text))
        }
        alert.accessoryView = extras.count > 1 ? Self.stacked(extras) : extras.first
        // NSAlert gives its first button Return; its own actions end a modal session there isn't.
        let allow = alert.addButton(withTitle: names?.allow ?? "Allow"), deny = alert.addButton(withTitle: names?.deny ?? "Don't Allow")
        alert.layout()
        for button in [allow, deny] {
            button.keyEquivalent = ""
            button.target = self
        }
        allow.action = #selector(allowed)
        deny.action = #selector(denied)
        buttons = (allow, deny)
        panel.defaultButtonCell = nil
        (panel as? NSPanel)?.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
    }

    /// Over the window when it is on screen, else on its own. Never key, never activating Tako.
    func show(over window: NSWindow?) {
        if let window, window.isVisible, !window.isMiniaturized {
            let frame = window.frame, size = panel.frame.size
            panel.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
            window.addChildWindow(panel, ordered: .above)
        } else {
            panel.center()
            panel.orderFront(nil)
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: title + ". " + message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Every way to press Allow ends here: a click, the keyboard, VoiceOver.
    @objc private func allowed() {
        guard takesAllow() else { return }
        finish(true)
    }

    @objc private func denied() { finish(false) }

    /// The agent that asked gave up, so there is nothing left to answer.
    func takeBack() { finish(false) }

    private func finish(_ answer: Bool) {
        guard let completion else { return }
        self.completion = nil
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        completion(answer)
    }

    private static func terms(_ offer: SwarmOffer) -> NSView {
        let view = NSHostingView(rootView: SwarmTermsView(offer: offer).frame(width: scrollSize.width))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        return view
    }

    /// One above the other, first on top, in a frame the alert can measure.
    private static func stacked(_ views: [NSView]) -> NSView {
        let height = views.reduce(CGFloat(views.count - 1) * Space.m) { $0 + $1.frame.height }
        let box = NSView(frame: NSRect(origin: .zero, size: NSSize(width: scrollSize.width, height: height)))
        var top = height
        for view in views {
            top -= view.frame.height
            view.setFrameOrigin(NSPoint(x: 0, y: top))
            box.addSubview(view)
            top -= Space.m
        }
        return box
    }

    private static func scrolling(_ text: String) -> NSView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(origin: .zero, size: scrollSize)
        if let view = scroll.documentView as? NSTextView {
            view.string = text
            view.isEditable = false
            view.font = Typeface.codeSmallNS
        }
        return scroll
    }
}

/// The confirmations agents have raised, shown one at a time in the order they came.
@MainActor
final class AgentConfirmations {
    private(set) var waiting: [AgentConfirmation] = []
    private let notifier: AttentionNotifier
    private let window: () -> NSWindow?
    /// Seconds on a clock that only goes forward; tests set their own.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// When the question last on screen went away.
    private var lastGone: TimeInterval?

    /// A question that takes another's place ignores Allow this long: the press may have been under
    /// way for the one before, which the agent took back or a first click just answered.
    static let settleTime: TimeInterval = 0.5

    init(notifier: AttentionNotifier, window: @escaping () -> NSWindow?) {
        self.notifier = notifier
        self.window = window
    }

    /// Returns what takes the question down again, unanswered, wherever it is in line.
    @discardableResult
    func ask(_ title: String, _ message: String, offer: SwarmOffer? = nil, buttons: (allow: String, deny: String)? = nil,
             completion: @escaping (Bool) -> Void) -> () -> Void {
        var id: UUID?
        let confirmation = AgentConfirmation(title: title, message: message, offer: offer, buttons: buttons) { [weak self] answer in
            if let id { self?.answered(id) }
            completion(answer)
        }
        id = confirmation.id
        waiting.append(confirmation)
        if waiting.count == 1 { present(confirmation) }
        let takeBack: () -> Void = { [weak confirmation] in confirmation?.takeBack() }
        guard !NSApp.isActive else { return takeBack }
        notifier.postConfirmation(id: confirmation.id, title: title, body: message)
        if !TestHost.isActive { NSApp.requestUserAttention(.criticalRequest) }
        return takeBack
    }

    /// The user came to answer: from a banner, or by bringing the window back.
    func bringForward() {
        guard let first = waiting.first else { return }
        first.panel.parent?.removeChildWindow(first.panel)
        first.show(over: window())
    }

    /// Hiding the window takes the floating question with it; it comes back with the window.
    func showIfHidden() {
        if let first = waiting.first, !first.panel.isVisible { first.show(over: window()) }
    }

    private func answered(_ id: UUID) {
        let wasShown = waiting.first?.id == id
        waiting.removeAll { $0.id == id }
        notifier.clearConfirmation(id: id)
        // One taken back further down the line leaves the question on screen as it is.
        guard wasShown else { return }
        lastGone = clock()
        if let next = waiting.first { present(next) }
    }

    private func present(_ confirmation: AgentConfirmation) {
        let shown = clock()
        if let lastGone, shown - lastGone < Self.settleTime {
            confirmation.takesAllow = { [clock] in clock() - shown >= Self.settleTime }
        }
        confirmation.show(over: window())
    }
}
