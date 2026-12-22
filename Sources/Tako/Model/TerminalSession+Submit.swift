import Foundation

/// Text Tako typed into a terminal and hasn't submitted yet.
struct PendingReturn {
    enum Hold: Equatable {
        /// A permission prompt, question or menu is up: Return would answer it.
        case dialog
        /// The user typed into the same prompt: Return would send their words.
        case user
        /// The cloud pane lost its box.
        case detached

        func reason(_ label: String) -> String {
            switch self {
            case .dialog: return "a prompt opened in @\(label) as it was typed; it goes in once that is answered"
            case .user: return "the user is typing in @\(label)'s prompt; it goes in with what they send, or after it"
            case .detached: return "@\(label) lost its cloud box as it was typed; it goes in once it's back"
            }
        }
    }

    let id = UUID()
    /// Nil for Tako's own commands (/rename, /exit): nobody waits to hear about those.
    var message: AgentMessage?
    let text: String
    let countsAsWork: Bool
    /// Typed into a dialog on purpose, as the user's answer to it.
    let answersDialog: Bool
    /// The user's keystroke count when it was typed.
    var userEdits: Int
    var held: Hold?
    /// What held it is gone, seen once: Return waits for a second look.
    var cleared = false
    var looks = 0
    /// Told once: nil when Return was pressed, or why it wasn't.
    var onReturn: ((String?) -> Void)?
}

/// The gap between typing a message and pressing Return. The screen can change in it: Return on a
/// dialog that just opened approves it, and Return after the user typed sends their half-written
/// words. So the screen is read again right before Return, and the message is held if either
/// happened.
extension TerminalSession {
    /// Lets the paste land before Return, so TUIs don't treat it as part of the paste.
    static let returnDelay: TimeInterval = 0.12
    private static let quickLooks = 40

    func submitTyped(_ pending: PendingReturn) {
        pendingReturn = pending
        lookBeforeReturn(pending.id, after: Self.returnDelay)
    }

    /// Calls `done` once `message` is submitted (nil), or held (why).
    func whenReturned(_ message: String, _ done: @escaping (String?) -> Void) {
        guard let pending = pendingReturn, pending.message?.id == message else { return done(nil) }
        if let held = pending.held { return done(held.reason(label)) }
        pendingReturn?.onReturn = done
    }

    private func lookBeforeReturn(_ id: UUID, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingReturn?.id == id else { return }
            self.returnDue()
        }
    }

    /// Presses Return if the screen still allows it; otherwise holds and looks again.
    func returnDue() {
        guard var pending = pendingReturn else { return }
        // A shell or server takes what is typed as it comes: there is no dialog to protect.
        guard kind.isAgent else { return pressReturn(pending) }
        if case .exited = state { return requeueUnsubmitted() }
        if let hold = returnHold(pending) {
            pending.cleared = false
            // Keys pressed while the dialog is up answer the dialog.
            if hold == .dialog { pending.userEdits = userEdits }
            if hold == .user, !userDraftInProgress, !promptHolds(pending.text) { return lostFromPrompt(pending) }
            return keepHolding(pending, hold)
        }
        guard pending.held != nil else { return pressReturn(pending) }
        // The dialog may have taken the text with it, and may not be the last one: look twice.
        guard pending.cleared else {
            pending.cleared = true
            pending.userEdits = userEdits
            pendingReturn = pending
            return lookBeforeReturn(pending.id, after: 0.25)
        }
        promptHolds(pending.text) ? pressReturn(pending) : lostFromPrompt(pending)
    }

    private func returnHold(_ pending: PendingReturn) -> PendingReturn.Hold? {
        if !reachable { return .detached }
        if !pending.answersDialog, state.needsAttention || dialogOnScreen { return .dialog }
        // The key that answered the dialog was counted after the last look; see `cleared`.
        if pending.held == .dialog, !pending.cleared { return nil }
        return userEdits != pending.userEdits ? .user : nil
    }

    private func keepHolding(_ pending: PendingReturn, _ hold: PendingReturn.Hold) {
        var pending = pending
        let first = pending.held == nil
        pending.held = hold
        pending.looks += 1
        let tell = pending.onReturn
        pending.onReturn = nil
        pendingReturn = pending
        if first {
            let why = hold.reason(label)
            record(.note, "Held a typed message: " + why)
            if let message = pending.message, message.from != nil {
                // It hears now that the message waits, so it hears again when it lands.
                pendingReturn?.message?.toldWaiting = true
                store?.messageHeld(message, to: self, why: why, tellSender: tell == nil)
            }
            tell?(why)
        }
        lookBeforeReturn(pending.id, after: pending.looks < Self.quickLooks ? 0.25 : 2)
    }

    /// Sumi or the user answers, in words, the dialog that holds a message back. The message keeps
    /// waiting for the prompt under it.
    func answerOverHeld(_ text: String) {
        surface.sendText(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.returnDelay) { [weak self] in self?.surface.sendReturn() }
    }

    func pressReturn(_ pending: PendingReturn) {
        pendingReturn = nil
        guard reachable else { return }
        // Recorded first: a crash right after Return must not send it again.
        if let message = pending.message { store?.messageOutcome(message, to: self, .delivered, via: "typed") }
        if let message = pending.message, message.from != nil { recentlySubmitted = recentlySubmitted.suffix(9) + [message] }
        surface.sendReturn()
        noteDraft(false)
        if pending.countsAsWork, kind.isAgent { apply(.userSubmitted, source: "message") }
        pending.onReturn?(nil)
        resumeQueue()
    }

    /// The text is no longer in the prompt and was never submitted.
    private func lostFromPrompt(_ pending: PendingReturn) {
        putBack(pending, why: "it was cleared from @\(label)'s prompt before it went in; it is typed again once the prompt is free")
        resumeQueue()
    }

    /// The message goes back to the queue, a command of Tako's own is dropped. A sender still
    /// waiting to hear is told why, and so hears again when it lands.
    private func putBack(_ pending: PendingReturn, why: String) {
        pendingReturn = nil
        if var message = pending.message {
            if pending.onReturn != nil, message.from != nil { message.toldWaiting = true }
            requeueFront(message)
        }
        pending.onReturn?(why)
    }

    /// The user pressed Return themselves with the typed message in the prompt: it went with it.
    func userSubmittedPending() {
        guard let pending = pendingReturn, pending.held != .dialog, !state.needsAttention, !dialogOnScreen else { return }
        pendingReturn = nil
        if let message = pending.message { store?.messageOutcome(message, to: self, .delivered, via: "sent by the user") }
        pending.onReturn?(nil)
    }

    /// The process the text was typed into is gone, and the text with it.
    func requeueUnsubmitted() {
        guard let pending = pendingReturn else { return }
        putBack(pending, why: "@\(label) stopped before it went in")
    }

    /// Gives up on a command of Tako's own without pressing Return.
    func abandonReturn() {
        guard let pending = pendingReturn, pending.message == nil else { return }
        pendingReturn = nil
        // Still in the prompt, it holds messages back as a draft of the user's would, instead of
        // going out in front of the next one.
        if promptHolds(pending.text) { noteDraft(true) }
    }

    /// The input box still holds the text Tako typed: its start, or the CLI's stand-in for a long
    /// paste ("[Pasted text #1 +20 lines]").
    private func promptHolds(_ text: String) -> Bool {
        PromptScreen.promptHolds(text, screen: surface.readViewport(), kind: kind)
    }
}

extension PromptScreen {
    /// The CLI's prompt line starts with `text`, or shows a paste in its place.
    static func promptHolds(_ text: String, screen: String, kind: SessionKind) -> Bool {
        let marker = kind.adapter?.promptMarker ?? "❯"
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let prompt = lines.last(where: { $0.hasPrefix(marker) }) else { return false }
        let shown = prompt.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        let start = (text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text).trimmingCharacters(in: .whitespaces).prefix(12)
        return (!start.isEmpty && shown.hasPrefix(start)) || shown.contains("[Pasted ")
    }
}
