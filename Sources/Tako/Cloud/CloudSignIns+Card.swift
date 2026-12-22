import AppKit

/// What a cloud agent's card says and offers when its sign-in is missing or refused: one button,
/// for the thing that fixes it.
extension CloudSignIns {
    enum Fix: Equatable {
        /// The box waits for a sign-in in a browser: opens the page, with its code copied.
        case openPage(BoxLogin, box: String, others: Int)
        /// The account is signed out here, which one sign-in fixes for every box.
        case signInOnMac
        case sendAgain
        /// Codex on this Mac could sign the agent in, or a Claude token is there: asks, then sends.
        case share
        case addToken
        case signInOnBox

        var title: String {
            switch self {
            case .openPage(_, _, let others): return others == 0 ? "Open Sign-In Page" : "Sign In to \(others + 1) Boxes"
            case .signInOnMac: return "Sign In on This Mac"
            case .sendAgain: return "Send Sign-In Again"
            case .share: return "Use This Mac's Sign-In"
            case .addToken: return "Add Token…"
            case .signInOnBox: return "Sign In on the Box"
            }
        }

        var help: String {
            switch self {
            case .openPage(let login, let box, let others):
                let next = others == 0 ? "" : ". The next box's page opens when this one is done"
                guard let code = login.code else { return "Opens the page for \(box) in your browser. Paste the code it gives you in this agent's pane" + next }
                return "Opens the page for \(box) in your browser and copies the code \(code) to paste there" + next
            case .signInOnMac: return "Opens a terminal that signs the account in here. Tako then sends it to your boxes"
            case .sendAgain: return "Gets a new token from this Mac's Codex and sends it to the box"
            case .share: return "Asks what you agree to, then starts the agent again on the same conversation"
            case .addToken: return "Opens Settings › Accounts, where Claude's token for boxes is kept"
            case .signInOnBox: return "Starts the agent again with a sign-in for this box, on the same conversation"
            }
        }
    }

    func fix(for id: UUID, kind: SessionKind, account: AgentAccount) -> Fix {
        if let login = logins[id] { return .openPage(login, box: boxNames[id] ?? "this box", others: queue.others(than: id)) }
        let sent = isOnAccount(id)
        switch kind {
        case .claude where !sources.usesClaudeToken: return .signInOnBox
        case .claude where sent: return .addToken
        case .claude: return claudeTokens.contains(account.key) && grants[account] != .declined ? .share : .signInOnBox
        case .codex where sent: return trouble[account.key] == nil ? .sendAgain : .signInOnMac
        case .codex: return grants[account] == .declined ? .signInOnBox : .share
        default: return .signInOnBox
        }
    }

    func perform(_ fix: Fix, for session: TerminalSession, account: AgentAccount, store: SessionStore) {
        switch fix {
        case .openPage(let login, _, _): open(login, for: session, store: store)
        case .signInOnMac: store.signIn(account)
        case .sendAgain: Task { await sendAgain(session, account: account) }
        case .share:
            grants[account] = nil
            startAgain(session)
        case .addToken:
            addingToken = account.key
            AccountsController.shared.show(.accounts)
        case .signInOnBox:
            signingInAgain.insert(session.id)
            startAgain(session)
            queue.want(session.id)
        }
    }

    /// The page in the browser, its code copied, and the pane in front: Claude's page gives a code
    /// to paste there.
    private func open(_ login: BoxLogin, for session: TerminalSession, store: SessionStore) {
        if let code = login.code {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
        queue.opened(session.id)
        store.select(session)
        NSWorkspace.shared.open(login.page)
    }

    private func sendAgain(_ session: TerminalSession, account: AgentAccount) async {
        guard await renew(account, force: true) else {
            session.record(.failure, trouble[account.key] ?? "The box didn't take the sign-in. Tako tries again with the agent's next start")
            return
        }
        session.record(.note, "Sent this Mac's Codex sign-in to the box again")
        clear(session)
        // At its own sign-in screen Codex doesn't look for a new one.
        if session.lastHookAt == .distantPast { startAgain(session) }
    }

    /// The same conversation, on the box, with the sign-in as it is now.
    /// `byUser`: they asked for this agent, so its box may start for it.
    func startAgain(_ session: TerminalSession, byUser: Bool = true) {
        clear(session)
        CloudSessions.replaceAgent(session.id, byUser: byUser)
        session.restart()
    }

    private func clear(_ session: TerminalSession) {
        flagged[session.id] = nil
        logins[session.id] = nil
        // Only this: a usage limit on the same card is still one.
        if session.signInNeeded { session.signInNeeded = false }
        guard queue.waiting.contains(session.id) else { return }
        if let next = queue.done(session.id), let login = logins[next], let store = session.store,
           let waiting = store.sessions.first(where: { $0.id == next }) { open(login, for: waiting, store: store) }
    }

    // MARK: - Noticing

    /// Every process poll, for each cloud agent. Its hooks can't say that a sign-in is waited for
    /// or was refused; its screen does. Read while it starts, and once when a turn ends.
    func look(at session: TerminalSession, on box: String) {
        guard let use = uses[session.id], use.account.kind != .claude || use.way == .box else { return }
        if session.lastHookAt == .distantPast, session.state == .starting || session.state.needsAttention || flagged[session.id] == .waiting {
            return lookForLogin(session, use, box)
        }
        let trouble = use.way == .sent ? trouble[use.account.key] : nil
        if let trouble { return flag(session, .onMac, trouble) }
        // The box is signed in, or the account works again here.
        if flagged[session.id] == .waiting || flagged[session.id] == .onMac { clear(session) }
        // A new turn began.
        if flagged[session.id] != nil, !session.signInNeeded { flagged[session.id] = nil }
        guard use.account.kind == .codex, session.state != .working, looked[session.id] != session.stateChangedAt else { return }
        looked[session.id] = session.stateChangedAt
        guard SignInWords.refused(session.surface.readViewport()) else { return }
        // Whatever the box has, it gets what this Mac has now.
        sendAgainSoon(session.id)
        flag(session, .refused, "Codex's sign-in was refused on the box")
    }

    private func lookForLogin(_ session: TerminalSession, _ use: Use, _ box: String) {
        let screen = session.surface.readViewport()
        let login = BoxLogin(screen)
        if logins[session.id] != login { logins[session.id] = login }
        if let login {
            waits(session, login, box)
        } else if use.way == .sent, PromptScreen.hasSignIn(screen, kind: session.kind) {
            let trouble = trouble[use.account.key]
            // Signed in again here: at this screen Codex doesn't look for it by itself.
            if trouble == nil, flagged[session.id] == .onMac { return startAgain(session, byUser: false) }
            flag(session, trouble == nil ? .waiting : .onMac, trouble ?? "Codex isn't signed in on the box")
        } else if flagged[session.id] != nil {
            clear(session)
        }
    }

    /// Boxes that start together make one notification, and one more that says there are others.
    private func waits(_ session: TerminalSession, _ login: BoxLogin, _ box: String) {
        if boxNames[session.id] != box { boxNames[session.id] = box }
        let news = queue.add(session.id)
        flag(session, .waiting, "\(session.kind.displayName) needs you to sign in on \(box), once", isTold: news != .first)
        if news == .second {
            session.store?.notifier.postLink(identifier: "cloud-sign-ins", title: "More boxes need a sign-in",
                                             body: "Press Sign In on any of their cards. The other pages follow, one at a time")
        }
        if queue.isWanted(session.id), let store = session.store { open(login, for: session, store: store) }
    }

    private func flag(_ session: TerminalSession, _ problem: Problem, _ reason: String, isTold: Bool = false) {
        if !session.signInNeeded { session.signInNeeded = true }
        guard flagged.updateValue(problem, forKey: session.id) != problem else { return }
        session.record(.failure, reason)
        guard !isTold else { return }
        session.store?.notifier.post(session: session, title: "@\(session.label)", body: reason, foreground: true, kind: .note)
    }

    /// A Claude account has a new token: the agents that were refused start again with it. A
    /// running Claude can't be given one.
    func restartRefused(_ account: AgentAccount, sessions: [TerminalSession]) {
        for session in sessions where session.signInNeeded && uses[session.id]?.account == account { startAgain(session, byUser: false) }
    }
}

/// A question on screen that can be taken back.
@MainActor
private final class OpenQuestion {
    var answer: CheckedContinuation<Bool, Never>?
    var dismiss: (() -> Void)?

    func end(_ yes: Bool) {
        answer?.resume(returning: yes)
        answer = nil
    }

    func takeBack() {
        guard answer != nil else { return }
        end(false)
        dismiss?()
    }
}

extension SessionStore {
    /// The user's answer to a question of Tako's own.
    func confirmed(_ title: String, _ message: String) async -> Bool {
        await withCheckedContinuation { answer in confirm(title, message) { answer.resume(returning: $0) } }
    }

    /// The same, but the question goes away when the task that asks is cancelled. That is no yes.
    func confirmedUnlessCancelled(_ title: String, _ message: String, buttons: (allow: String, deny: String)? = nil) async -> Bool {
        let question = OpenQuestion()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                question.answer = answer
                agentTools.dismissQuestion = nil
                agentTools.buttonsBeingAsked = buttons
                confirm(title, message) { question.end($0) }
                agentTools.buttonsBeingAsked = nil
                question.dismiss = agentTools.dismissQuestion
                agentTools.dismissQuestion = nil
            }
        } onCancel: {
            Task { @MainActor in question.takeBack() }
        }
    }

    /// A cloud agent's conversation is on the box, where every account finds it: the move ends the
    /// agent there and starts it again on the other account's sign-in. False when nothing moves.
    func moveOnBox(_ session: TerminalSession, to account: AgentAccount) -> Bool {
        guard sessions.contains(where: { $0 === session }), !session.isMoving else { return false }
        let carryOn = session.limitStop != nil
        keepChosenModes(session)
        session.spec.account = account.isDefault ? nil : account.id
        // What it had said was of the other account.
        session.usage.limits = nil
        session.forgetFailure()
        session.record(.note, "Moved to the \(account.name) account, on the same conversation. Not carried: background commands and permissions allowed for that session only")
        persist()
        CloudSignIns.shared.startAgain(session)
        if carryOn { _ = session.deliver(Self.continueAfterMove, from: nil) }
        return true
    }
}
