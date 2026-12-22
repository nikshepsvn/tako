import Carbon

/// How much choosing one option of a menu lets an agent do.
enum OptionGrant: Equatable {
    /// Turning the request down, or answering the agent's own question.
    case nothing
    /// The one request that is waiting.
    case thisRequest
    /// More than that ("don't ask again", another permission mode), or Tako can't tell.
    case moreOrUnclear

    /// The options that allow one request and nothing after it, whole, as each CLI words them.
    /// Anything not here needs the user's yes, so an option a CLI adds or rewords is asked about
    /// rather than let through.
    private static func oneTime(_ kind: SessionKind) -> Set<String> {
        switch kind {
        case .claude: return ["yes", "yes, manually approve edits", "yes, and manually approve edits"]
        case .codex: return ["yes, proceed", "yes, just this once"]
        case .agy: return ["yes, allow tool call", "yes, allow once", "yes, accept this change"]
        default: return []
        }
    }

    /// `ofRequest`: the menu is the dialog of a permission request Tako knows. A plain "Yes" to
    /// anything else could be a yes to anything.
    static func of(_ option: String, kind: SessionKind, ofRequest: Bool) -> OptionGrant {
        // Codex ends an option with its shortcut: "Yes, proceed (y)".
        let text = option.lowercased().replacingOccurrences(of: #"\s*\([a-z]\)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if isRefusal(text) { return .nothing }
        return ofRequest && oneTime(kind).contains(text) ? .thisRequest : .moreOrUnclear
    }

    /// "No" and "No, …", but not a choice that only starts with the letters ("No sandbox").
    static func isRefusal(_ option: String) -> Bool {
        let text = option.lowercased().trimmingCharacters(in: .whitespaces)
        return text == "no" || text.hasPrefix("no,") || text.hasPrefix("no (")
    }
}

/// The numbered menu on an agent's screen, with the line that says what it is about.
struct ScreenMenu {
    var heading = ""
    var options: [(number: Int, text: String)] = []
    var highlighted: Int?

    init(_ screen: String, kind: SessionKind) {
        options = PromptScreen.menu(screen, kind: kind)
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = options.first,
              let start = lines.lastIndex(where: { line in
                  PromptScreen.options(line).first.map { $0.number == first.number && $0.text == first.text } ?? false
              }) else { return }
        heading = lines[..<start].last { $0.contains(where: \.isLetter) } ?? ""
        highlighted = PromptScreen.highlighted(lines[start...].joined(separator: "\n"))
    }

    func text(of number: Int) -> String? { options.first { $0.number == number }?.text }

    enum KeyEffect: Equatable {
        /// They move the cursor or leave the menu.
        case nothing
        case picks(Int)
        case unclear
    }

    /// What `keys` do to this menu. Only a choice Tako can follow to one option counts as that
    /// option; keys pressed after a choice land on a screen nobody has read yet.
    func effect(of keys: [String]) -> KeyEffect {
        var cursor = highlighted
        var effect = KeyEffect.nothing
        var closed = false
        for raw in keys {
            guard let key = NamedKey(raw) else { return .unclear }
            let plain = !key.control && !key.shift && !key.alt
            if (plain && key.keyCode == kVK_Escape) || (key.control && key.keyCode == kVK_ANSI_C) {
                closed = true
                continue
            }
            guard plain, !closed else { return .unclear }
            switch key.keyCode {
            case kVK_UpArrow, kVK_DownArrow:
                cursor = cursor.map { $0 + (key.keyCode == kVK_DownArrow ? 1 : -1) }.flatMap { text(of: $0) == nil ? nil : $0 }
            case kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
                cursor = nil
            case kVK_Return:
                guard let chosen = cursor else { return .unclear }
                effect = .picks(chosen)
                closed = true
            default:
                guard let number = Int(key.text), text(of: number) != nil else { return .unclear }
                effect = .picks(number)
                closed = true
            }
        }
        return effect
    }
}

extension SessionStore {
    /// choose_option: a choice that outlives this one request, or that Tako can't place, needs the
    /// user's yes. `numbers` past the first answer the next questions of a form.
    func choiceRefusal(_ session: TerminalSession, menu: ScreenMenu, numbers: [Int], userApproved: Bool) -> DelegationError? {
        if answersNoPermission(session) {
            guard let form = session.pendingQuestion, !form.selectsByNumber else { return nil }
            // One number too many lands on whatever the agent asks next.
            if numbers.count <= form.items.count || form.items.allSatisfy(\.multiSelect) { return nil }
        } else if numbers.count == 1, let option = numbers.first.flatMap(menu.text),
                  OptionGrant.of(option, kind: session.kind, ofRequest: waitsOnKnownRequest(session)) != .moreOrUnclear {
            return nil
        }
        let ask = choiceAsk(session, menu: menu, numbers: numbers, tool: "choose_option again with the same option")
        return oneTimeRefusal(ask, userApproved: userApproved, session: session)
    }

    /// press_keys: Shift-Tab changes how much the agent may do without asking, and what it lands on
    /// can't be known beforehand. Keys that answer a dialog get choose_option's check.
    func keysRefusal(_ session: TerminalSession, keys: [String], userApproved: Bool) -> DelegationError? {
        let modeKeys = keys.compactMap { NamedKey($0) }.filter { $0.shift && $0.keyCode == kVK_Tab }
        if !modeKeys.isEmpty {
            // A yes to changing the mode is none to whatever the other keys do.
            guard modeKeys.count == keys.count else { return DelegationError("press shift-tab in a call of its own; it needs the user's yes") }
            return modeKeyRefusal(session, userApproved: userApproved)
        }
        guard !answersNoPermission(session), approvals[session.id] != nil || !session.showsAgentPrompt else { return nil }
        let menu = ScreenMenu(session.surface.readViewport(), kind: session.kind)
        switch menu.effect(of: keys) {
        case .nothing: return nil
        case .picks(let number):
            guard let option = menu.text(of: number),
                  OptionGrant.of(option, kind: session.kind, ofRequest: waitsOnKnownRequest(session)) == .moreOrUnclear else { return nil }
            return oneTimeRefusal(choiceAsk(session, menu: menu, numbers: [number], tool: "press_keys again with the same keys"),
                                  userApproved: userApproved, session: session)
        case .unclear:
            return unreadRefusal(session, menu: menu, doing: "press " + keys.joined(separator: " "),
                                 tool: "press_keys again with the same keys", userApproved: userApproved)
        }
    }

    /// type_text: the CLI may take a letter or digit typed over its dialog as the answer.
    func typedRefusal(_ session: TerminalSession, text: String, userApproved: Bool) -> DelegationError? {
        let menu = ScreenMenu(session.surface.readViewport(), kind: session.kind)
        guard !answersNoPermission(session), approvals[session.id] != nil || session.dialogOnScreen || !menu.options.isEmpty else { return nil }
        return unreadRefusal(session, menu: menu, doing: "type \"\(text)\"", tool: "type_text again with the same text", userApproved: userApproved)
    }

    private func modeKeyRefusal(_ session: TerminalSession, userApproved: Bool) -> DelegationError? {
        let ask = SumiAsk(key: "\(session.id)|modeKey", what: "changing @\(session.label)'s permission mode with Shift-Tab",
                          question: "Press Shift-Tab in @\(session.label)? It changes what @\(session.label) may do without asking, "
                              + "and can end at Full Access.",
                          then: "press_keys again with user_approved true. For a mode you can name, use set_mode instead")
        return oneTimeRefusal(ask, userApproved: userApproved, session: session)
    }

    /// set_mode: a mode that lets the agent do more unasked is the user's call, here as in a dialog.
    /// Going to a stricter one is free. Full Access is asked about each time, whatever it is in now.
    func modeRefusal(_ session: TerminalSession, to mode: PermissionMode, userApproved: Bool) -> DelegationError? {
        let now = modeNow(session)
        guard mode == .fullAccess || mode.allowsMore(than: now) else { return nil }
        let question = mode == .fullAccess ? "Give @\(session.label) Full Access? It would never ask before running anything."
            : "Switch @\(session.label) from \(now.title) to \(mode.title)? \(mode.detail)"
        let ask = SumiAsk(key: "\(session.id)|mode|\(mode.rawValue)", what: "\(mode.title) for @\(session.label)",
                          question: question, then: "set_mode again with user_approved true")
        return oneTimeRefusal(ask, userApproved: userApproved, session: session)
    }

    /// What Claude's footer shows, as the user may have changed it with Shift-Tab, else the mode it
    /// was launched in. With neither it is on the CLI's default, taken to be the one that asks first.
    private func modeNow(_ session: TerminalSession) -> PermissionMode {
        let launched = session.spec.options?.mode ?? .supervised
        guard session.kind == .claude, !session.isAsleep, !session.dialogOnScreen else { return launched }
        let screen = session.surface.readViewport()
        guard PromptScreen.showsClaudePrompt(screen) else { return launched }
        // The footer only: the conversation above it may say the same words.
        return PromptScreen.claudeMode(screen.split(separator: "\n").suffix(5).joined(separator: "\n")) ?? launched
    }

    /// One yes, one choice, as for set_mode: the same menu later is a new question.
    private func oneTimeRefusal(_ ask: SumiAsk, userApproved: Bool, session: TerminalSession) -> DelegationError? {
        if let refusal = consentRefusal(ask, userApproved: userApproved, session: session) { return refusal }
        sumiConsent.forget(prefix: ask.key)
        return nil
    }

    private func unreadRefusal(_ session: TerminalSession, menu: ScreenMenu, doing: String, tool: String, userApproved: Bool) -> DelegationError? {
        let ask = SumiAsk(key: menuKey(session, menu) + "|" + doing, what: "\(doing) in @\(session.label)",
                          question: "On @\(session.label), \(doing)?\(about(menu)) Tako can't tell what that would allow.",
                          then: tool + " and user_approved true. To allow or deny one permission request, use answer_prompt")
        return oneTimeRefusal(ask, userApproved: userApproved, session: session)
    }

    private func choiceAsk(_ session: TerminalSession, menu: ScreenMenu, numbers: [Int], tool: String) -> SumiAsk {
        let chosen = numbers.count == 1 ? numbers.first.flatMap(menu.text) ?? "option \(numbers[0])"
            : "options " + numbers.map(String.init).joined(separator: ", ")
        return SumiAsk(key: menuKey(session, menu) + "|" + numbers.map(String.init).joined(separator: ","),
                       what: "choosing \"\(chosen)\"",
                       question: "On @\(session.label), choose \"\(chosen)\"?\(about(menu)) It may allow more than this one request.",
                       then: tool + " and user_approved true, otherwise pick an option that allows only this request, or a no")
    }

    private func about(_ menu: ScreenMenu) -> String { menu.heading.isEmpty ? "" : " The screen says: \(menu.heading)" }

    /// Under "always", so the yes goes when the wait does (`endConsent`). The whole menu is in it:
    /// a yes to "Yes" on one screen is none on the next.
    private func menuKey(_ session: TerminalSession, _ menu: ScreenMenu) -> String {
        let request = approvals[session.id]?.request ?? session.pendingRequest ?? session.state.detail ?? ""
        return (["\(session.id)|always|\(request)", menu.heading] + menu.options.map(\.text)).joined(separator: "|")
    }

    /// The agent's own question (AskUserQuestion) or its sign-in menu: no answer to either lets it
    /// do more. A menu read off a startup screen is neither: it may offer to skip permissions.
    private func answersNoPermission(_ session: TerminalSession) -> Bool {
        if session.state.detail?.hasPrefix("Sign in to ") == true { return true }
        guard let question = session.pendingQuestion, !question.items.isEmpty, !question.selectsByNumber else { return false }
        return approvals[session.id].map { $0.toolName == "AskUserQuestion" } ?? true
    }

    private func waitsOnKnownRequest(_ session: TerminalSession) -> Bool {
        guard case .needsInput(let reason) = session.state, !TerminalSession.isUsersOwn(reason) else { return false }
        return approvals[session.id] != nil || session.pendingRequest != nil
    }
}
