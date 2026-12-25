import AppKit
import SwiftUI

struct CloudMoveIssue: Equatable {
    var message: String
    var login: MoveLogin? = nil
    var project: CloudProject? = nil
    var connecting = false
    var loginPane: UUID?
    var signedIn = false
}

/// Only the identity of the failed destination. Never retain a credential in session state.
struct MoveLogin: Equatable {
    let box: String
    let kind: SessionKind
    let account: String

    func pane(_ shell: BoxShell) throws -> LaunchSpec {
        var spec = LaunchSpec(label: "cloud-sign-in", kind: .shell, cwd: NSHomeDirectory())
        spec.labelSource = .auto
        spec.cloudLoginScript = try command(shell, id: spec.id)
        return spec
    }

    /// Only navigate to a provider login page in the dedicated pane. No URL or code is persisted.
    func page(in screen: String) -> URL? {
        guard let login = BoxLogin(screen), let host = login.page.host?.lowercased(),
              login.page.password == nil, login.page.port == nil else { return nil }
        let path = login.page.path
        switch kind {
        case .claude:
            guard ["claude.ai", "claude.com", "console.anthropic.com", "platform.claude.com"].contains(host),
                  path == "/oauth/authorize" else { return nil }
        case .codex:
            guard host == "auth.openai.com", path == "/codex/device", login.code != nil else { return nil }
        case .agy:
            guard host == "accounts.google.com", path.hasPrefix("/o/oauth2/") else { return nil }
        default: return nil
        }
        return login.page
    }

    private func command(_ shell: BoxShell, id: UUID) throws -> String {
        guard CloudTransport.isSafePathPart(account), !shell.aliases.isEmpty else { throw MoveFailure("invalid cloud account or address") }
        let sign = BoxSignIn(kind: kind, account: account, way: .box)
        let status: String, login: String
        switch kind {
        case .claude: status = "claude auth status"; login = "claude auth login --claudeai"
        case .codex: status = "codex login status"; login = "codex login --device-auth"
        case .agy: status = "agy login --status"; login = "agy login --no-browser"
        default: throw MoveFailure("this session has no cloud login")
        }
        var setup = "unset HT_SESSION_ID CLAUDE_CONFIG_DIR CODEX_HOME; "
        if let home = sign.claudeHome { setup += "export CLAUDE_CONFIG_DIR=\"$HOME/\(home)\"; " }
        if let home = sign.codexHome { setup += "export CODEX_HOME=\"$HOME/\(home)\"; " }
        let name = sign.claudeHome == nil && sign.codexHome == nil ? "default" : account
        let check = "\"$HOME/.tako/bin/\"\(status) >/dev/null 2>&1"
        let remote = setup + "umask 077; mkdir -p /dev/shm/tako-signin || exit 1; "
            + "exec 8>/dev/shm/tako-signin/login-\(kind.rawValue)-\(name); flock -w 90 8 || exit 1; "
            + "\(check); case $? in 0) exit 0;; 1) echo '\(BoxSignIn.loginMarker)'; \"$HOME/.tako/bin/\"\(login) && \(check);; *) exit 1;; esac"
        let ssh = shell.aliases.map { alias in
            [shell.ssh, "-F", shell.configPath, "-tt", "-o", "BatchMode=yes", "-o", "ControlPath=none", alias, remote]
                .map(shellQuote).joined(separator: " ")
        }.reversed().reduce("") { next, command in
            next.isEmpty ? command : command + " || { [ $? -eq 255 ] && " + next + "; }"
        }
        let hint = kind == .codex ? "Enter the device code in your browser." : "Paste the code from your browser into this pane."
        let marker = "tako-login-\(id.uuidString)"
        return "unset TAKO_CLOUD_LOGIN; clear; echo '\(kind.displayName) • Cloud sign-in'; "
            + "echo '\(hint) You may need to sign in again after this box stops.'; echo 'If your browser does not open, follow the link below.'; "
            + "if " + ssh + "; then printf '\\033]2;\(marker)-ok\\007'; echo 'Signed in. Choose Retry Move on the original session.'; "
            + "else printf '\\033]2;\(marker)-failed\\007'; echo 'Sign-in incomplete. Choose Sign In on the original session to try again.'; fi; "
            + "echo 'Press Return to close this pane.'; if [ -t 0 ]; then stty -echo; read -r reply; fi"
    }
}

/// An agent's move as its card shows it.
struct CloudMoveProgress: Equatable {
    var text: String
    /// What the user types is kept for the prompt at the new place.
    var holdsKeys = false
    /// Only the move may start the terminal again.
    var holdsPane = true
    /// The user typed or pasted something that waits.
    var keepsText = false

    var line: String { text + (keepsText ? ". What you typed goes in after the move" : "") }
}

/// Moving an agent to its project's cloud box and back. Only ever because the user clicked it here
/// and said yes to what goes; `CloudMove` does the work.
extension SessionStore {
    private var moveJournal: MoveJournal { MoveJournal(directory: stateDirectory.appendingPathComponent("cloud")) }

    /// A Chrome helper belongs to the browser on this Mac.
    static func canMoveBetweenMachines(_ session: TerminalSession) -> Bool {
        !session.isSumi && !session.isChromeHelper && MoveConversation.supports(session.spec)
    }

    /// Waiting for an answer, on its way already, or gone.
    static func mayMoveNow(_ session: TerminalSession) -> Bool {
        if case .exited = session.state { return false }
        return canMoveBetweenMachines(session) && session.cloudMove == nil && !session.isMoving && !session.isWaking && !session.state.needsAttention
    }

    // MARK: - Asking

    static func canOfferMove(_ session: TerminalSession, toCloud: Bool, connected: Bool) -> Bool {
        connected && session.cloudMoveTarget == nil && session.spec.isCloud != toCloud && session.reachable && mayMoveNow(session)
    }

    func openMoveLogin(_ session: TerminalSession) {
        guard let issue = session.cloudMoveIssue, let login = issue.login, let project = issue.project,
              login.kind == session.kind, login.account == (session.spec.account ?? AgentAccount.defaultID),
              !session.spec.isCloud, !isPhoneModeOn else { return }
        if let id = issue.loginPane, let pane = sessions.first(where: { $0.id == id && $0.spec.cloudLoginScript != nil }) {
            select(pane)
            return
        }
        let loading = CloudMoveIssue(message: "Connecting for sign-in…", project: project, connecting: true)
        session.cloudMoveIssue = loading
        Task { @MainActor in
            defer { if session.cloudMoveIssue == loading { session.cloudMoveIssue = issue } }
            do {
                let cloud = CloudSessions.shared
                let endpoint = try await cloud.boxes.ensureRunning(project, .attach, fresh: true)
                guard endpoint.boxID == login.box else { throw MoveFailure("the cloud box changed") }
                let shell = try cloud.shellForLogin(endpoint)
                let spec = try login.pane(shell)
                guard !isPhoneModeOn, login.kind == session.kind, login.account == (session.spec.account ?? AgentAccount.defaultID),
                      session.cloudMoveIssue == loading, sessions.contains(where: { $0 === session }) else { return }
                session.cloudMoveIssue = issue
                let pane = create(spec)
                cloud.trackMoveLogin(pane.id, project: project)
                session.cloudMoveIssue?.loginPane = pane.id
                session.cloudMoveIssue?.message = "Finish signing in to \(login.kind.displayName) in the cloud sign-in pane."
                watchMoveLogin(pane, for: session, login: login)
            } catch {
                if session.cloudMoveIssue == loading {
                    session.cloudMoveIssue = CloudMoveIssue(message: "Sign-in unavailable. \(error). Retry Move to reconnect.")
                }
            }
        }
    }

    private func watchMoveLogin(_ pane: TerminalSession, for session: TerminalSession, login: MoveLogin) {
        Task { @MainActor [weak self, weak session, weak pane] in
            var candidate: URL?
            var opened = false
            for _ in 0..<600 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, let pane, let session, session.cloudMoveIssue?.loginPane == pane.id,
                      self.sessions.contains(where: { $0 === pane }) else { return }
                guard !opened, !self.isPhoneModeOn, self.selected === pane else { continue }
                let page = login.page(in: pane.surface.readViewport())
                // Wait for wrapped links to finish rendering before opening one, once.
                if let page, candidate == page {
                    opened = true
                    NSWorkspace.shared.open(page)
                }
                candidate = page
            }
        }
    }

    func finishMoveLogin(_ id: UUID, signedIn: Bool) {
        for session in sessions where session.cloudMoveIssue?.loginPane == id {
            guard var issue = session.cloudMoveIssue, let login = issue.login else { continue }
            CloudSessions.shared.endMoveLogin(id)
            issue.loginPane = nil
            issue.signedIn = signedIn
            issue.message = signedIn ? "\(login.kind.displayName) signed in. Retry Move to continue."
                : "Sign-in incomplete. Choose Sign In to try again."
            session.cloudMoveIssue = issue
        }
    }

    func requestCloudMove(_ session: TerminalSession, toCloud: Bool) {
        guard Self.canOfferMove(session, toCloud: toCloud, connected: CloudAvailability.shared.canMove) else { return }
        guard Self.mayMoveNow(session), cloudMoves[session.id] == nil, !isMoveCutOff(session.id) else { NSSound.beep(); return }
        let previous = session.cloudMoveIssue
        let preferred = previous?.login?.kind == session.kind && previous?.login?.account == (session.spec.account ?? AgentAccount.defaultID)
            ? previous?.project?.key : nil
        session.cloudMoveIssue = nil
        session.cloudMoveTarget = toCloud ? .toBox : .toMac
        Task { @MainActor [weak self, weak session] in
            guard let session else { return }
            defer { if session.cloudMove == nil { session.cloudMoveTarget = nil } }
            guard let self else { return }
            let cloud = CloudAvailability.shared
            await cloud.refresh()
            guard cloud.canMove else {
                session.cloudMoveIssue = CloudMoveIssue(message: "Cloud disconnected. Check Settings › Cloud, then retry.")
                return
            }
            guard self.sessions.contains(where: { $0 === session }),
                  session.spec.isCloud != toCloud, session.reachable, Self.mayMoveNow(session),
                  self.cloudMoves[session.id] == nil else { return }
            do {
                guard let (question, answer, yes) = try await self.askToMove(session, preferred: preferred) else {
                    session.cloudMoveIssue = previous
                    return
                }
                guard self.sessions.contains(where: { $0 === session }), session.spec.isCloud != toCloud else {
                    if toCloud { BoxPlaces.shared.givenUp(by: session.id) }
                    return
                }
                self.startCloudMove(session, project: question.project, interrupting: answer == .interrupt, yes: yes)
            } catch {
                let why = "\(error)"
                session.cloudMoveIssue = CloudMoveIssue(message: MoveFailure.sentence(why))
                self.report(UserFacingError(headline: "@\(session.label) can't move now.", detail: MoveFailure.sentence(why)))
            }
        }
    }

    /// Reads what would go, off the main thread, finds the box it would go to, and asks with that
    /// box's price. Nil at a no. `again`: why the user is asked once more.
    func askToMove(_ session: TerminalSession, again: String? = nil, preferred: String? = nil) async throws -> (CloudMoveQuestion, CloudMoveQuestion.Answer, MoveYes)? {
        let spec = session.spec
        let sharing = sessions.filter { $0 !== session && $0.kind.isAgent && !$0.spec.isCloud && $0.spec.workPath == spec.workPath }.map { "@" + $0.label }
        var question = try await Task.detached { try CloudMoveQuestion.read(spec, sharing: sharing) }.value
        // The box a new agent would get, with the question a new one would ask when all are full.
        let placed = Date()
        if question.toBox {
            guard let place = await place(spec, preferred: preferred) else { return nil }
            question.project.box = CloudProject.number(of: place.slot.key)
            if let note = place.note { session.record(.note, note) }
        }
        question.cost = await Self.cost(of: question.project)
        question.movingKind = session.kind
        question.stops = Self.stoppedByMove(session)
        question.isWorking = session.state == .working
        question.losesChrome = question.toBox ? AgentBrowser.agentsMayUseOutsideChrome : chromeHelpers.isOn(session.id)
        question.again = again
        let answer = await withCheckedContinuation { done in CloudMoveQuestion.ask(question, label: session.label) { done.resume(returning: $0) } }
        guard let answer else {
            if question.toBox { BoxPlaces.shared.givenUp(by: session.id) }
            return nil
        }
        return (question, answer, MoveYes(cost: question.cost, at: Date(), placed: placed))
    }

    static func cost(of project: CloudProject) async -> CloudStart? {
        await Task.detached { CloudStart.read(folder: project.root, asked: true, box: project.key) }.value
    }

    // MARK: - Moving

    /// `yes`: what the user agreed to. Without one only a box that runs is used.
    func startCloudMove(_ session: TerminalSession, project: CloudProject, interrupting: Bool, yes: MoveYes?, places: MovePlaces? = nil) {
        // The question may have been open for a while.
        guard Self.mayMoveNow(session) || (session.state.needsAttention && session.cloudMove == nil), cloudMoves[session.id] == nil, !isMoveCutOff(session.id) else { return }
        let toBox = !session.spec.isCloud
        let mover = SessionMover(session, in: self, yes: yes)
        let move = CloudMove(mover, direction: toBox ? .toBox : .toMac, spec: session.spec, project: project,
                             places: places ?? CloudSessions.shared.movePlaces(mayStart: yes?.cost != nil, for: session.id), journal: moveJournal)
        move.usualMode = AppSettings.defaultMode
        cloudMoves[session.id] = move
        session.cloudMoveIssue = nil
        session.cloudMoveTarget = move.record.direction
        session.cloudMove = CloudMoveProgress(text: "Moving")
        session.record(.note, toBox ? "Moving to the cloud" : "Moving to this Mac")
        Task { @MainActor in
            do {
                let new = try await move.run(interrupting: interrupting)
                session.record(.note, toBox ? "Moved to the cloud with its conversation and its work. Its folder on this Mac stays as it is"
                    : "Moved to this Mac with its conversation and its work, into \(abbreviateHome(new.workPath)) on branch \(new.worktreeBranch ?? ""). "
                        + (move.branches.map { "Its other branches and stashes are new branches here: \($0). " } ?? "") + "Its mode here is \(new.options?.mode?.title ?? "the CLI's own")")
                if toBox {
                    // Counted by itself from here on, no longer by the place kept for it.
                    if let box = new.cloudBox { BoxPlaces.shared.arrived(on: box, agent: session.id) }
                } else {
                    self.chromeHelpers.stop(session.id, why: "it moved to this Mac")
                    self.recordWorktree(session.spec)
                    self.warmWorktree(session)
                }
            } catch {
                let why = "\(error)", place = toBox ? "on this Mac" : "in the cloud"
                if toBox { BoxPlaces.shared.givenUp(by: session.id) }
                session.record(.note, "Not moved, it goes on \(place): \(why)" + (move.left.map { ". " + $0 } ?? ""))
                if (error as? MoveFailure)?.isCancel != true {
                    session.cloudMoveIssue = CloudMoveIssue(message: MoveFailure.sentence(why), login: (error as? MoveFailure)?.login, project: move.record.project)
                    self.report(UserFacingError(headline: "@\(session.label) is still \(place).", detail: MoveFailure.sentence(why)))
                }
            }
            self.cloudMoves[session.id] = nil
            session.endCloudMove()
            if self.closingAfterMove.remove(session.id) != nil { self.close(session) }
        }
    }

    /// A step in the start of the box with that key, for the cards of agents waiting for it.
    func movesHear(_ text: String, on box: String) {
        for move in cloudMoves.values where move.record.project.key == box { move.boxSays(text) }
    }

    /// Closing waits for the move, which ends at its next step if it still can.
    func closeAfterMove(_ session: TerminalSession) {
        closingAfterMove.insert(session.id)
        cloudMoves[session.id]?.cancel()
        session.cloudMove?.text = "Closing once the move has stopped"
    }

    /// A hook event of a session that is moving. True for one of the box's copy before the move
    /// counts: it isn't the agent yet, so its card doesn't show it.
    func moveHeard(from session: TerminalSession, json: [String: Any], overBridge: Bool) -> Bool {
        guard let move = cloudMoves[session.id] else { return false }
        let isCopy = move.record.direction == .toBox ? overBridge : !overBridge
        // Under the same conversation: a CLI that didn't find it would have started a new one.
        if isCopy, MoveConversation.resumed(move.record.old, event: json) {
            move.reportedIn()
        } else if isCopy, overBridge, json["hook_event_name"] as? String == "SessionStart", json["agent_id"] == nil {
            move.unmatchedStart()
        }
        return overBridge && !session.spec.isCloud
    }

    // MARK: - After a crash

    /// What its last move left is still being cleaned up. A new one would share its record and its names.
    private func isMoveCutOff(_ id: UUID) -> Bool { movesCutOff.contains { $0.session == id } }

    /// Puts each agent whose move was cut off where the record of it says it lives. Runs before
    /// anything is started or saved.
    func cloudMovesSettled(_ specs: [LaunchSpec]) -> [LaunchSpec] {
        let found = moveJournal.unfinished()
        found.unreadable.forEach { EventLog.record("error", "couldn't read the record of a move: \($0)") }
        for record in found.records where record.direction == .toMac && (record.old.kind == .codex || record.old.kind == .agy) {
            let root = AccountStore.shared.given(record.old.account, kind: record.old.kind).homeDirectory
            do { try MoveHistoryLanding.recover(record, root: root) }
            catch { EventLog.record("error", "Cloud move history needs recovery: \(error)") }
        }
        movesCutOff = found.records
        guard !found.records.isEmpty else { return specs }
        let homes = Dictionary(found.records.map { ($0.session, $0.home) }, uniquingKeysWith: { $1 })
        return specs.map { spec in homes[spec.id].map(spec.living) ?? spec }
    }

    /// Ends what a cut-off move left at the other place, once the sessions are back and before
    /// their queued messages go on.
    func finishMovesCutOff() {
        // An agent this build couldn't read from the list wasn't put anywhere: its record stays, for
        // the run that can read it. Without the record it would come back at its old place.
        let records = movesCutOff.filter { record in
            sessions.contains { $0.id == record.session } || restoration.waiting[record.session] != nil || !restoration.hidesSessions
        }
        movesCutOff = records
        guard !records.isEmpty else { return }
        for record in records {
            let session = sessions.first { $0.id == record.session }
            if record.hasSwitched, let notice = record.notice, session != nil || restoration.waiting[record.session] != nil,
               !messagesHeld.contains(where: { $0.target == record.session && $0.message.text == notice }) {
                messagesHeld.insert(.init(target: record.session, targetLabel: record.old.label, message: AgentMessage(text: notice, from: nil), handedOver: false), at: 0)
            }
            if record.direction == .toBox, record.hasSwitched, record.old.isWorktree {
                let folder = record.old.workPath
                DispatchQueue.global(qos: .utility).async { MoveGit.lock(folder) }
            }
        }
        Task { @MainActor in
            defer { movesCutOff = [] }
            for record in records {
                let left = await cleanUp(after: record)
                sessions.first { $0.id == record.session }?.record(.note, record.afterCrash(left: left))
            }
            guard await persistNow() else { return }
            records.forEach { moveJournal.remove($0.session) }
        }
    }
}

extension SessionStore {
    /// Ends the copy a cut-off move left, and says what is still where the agent isn't.
    private func cleanUp(after record: MoveRecord) async -> String? {
        if record.leavesCopyOnBox { await CloudSessions.shared.endCopy(of: record.session, project: record.project) }
        if record.leavesParcelOnBox { await CloudSessions.shared.clearMove(of: record.session, project: record.project) }
        guard record.direction == .toBox, !record.hasSwitched else { return await Task.detached { record.leftHere() }.value }
        guard let copied = record.copied else { return nil }
        switch await CloudSessions.shared.takeBack(record) {
        case .nothing: return nil
        case .work: return record.place(copied) + ". It has changes of its own, so it stays there"
        case .unknown: return record.place(copied) + ". Tako takes it away once it reaches that box again"
        }
    }
}

/// The card of a real session, for `CloudMove`.
@MainActor
final class SessionMover: MovingAgent {
    private let session: TerminalSession
    private unowned let store: SessionStore
    private var yes: MoveYes?

    init(_ session: TerminalSession, in store: SessionStore, yes: MoveYes? = nil) { (self.session, self.store, self.yes) = (session, store, yes) }

    func settle(_ project: CloudProject) async throws -> MoveSettled {
        // Nothing was agreed to, so nothing can start and cost anything.
        guard var yes else { return MoveSettled(project: project) }
        let toBox = !session.spec.isCloud
        var project = project
        if toBox, !yes.holdsPlace(now: Date()) {
            yes.placed = Date()
            guard let place = await store.place(session.spec, preferred: project.key) else { throw MoveFailure("its project has no box for it any more") }
            project.box = CloudProject.number(of: place.slot.key)
        }
        guard let why = yes.lapsed(for: await SessionStore.cost(of: project), now: Date()) else {
            self.yes = yes
            return MoveSettled(project: project)
        }
        if toBox { BoxPlaces.shared.givenUp(by: session.id) }
        guard !store.isPhoneModeOn else {
            throw MoveFailure("\(why), and in Phone Mode nobody is at the Mac to say it again. Move it again when you are back")
        }
        show("Waiting for your answer: move it now?", holdsKeys: false)
        guard let (question, answer, newYes) = try await store.askToMove(session, again: why, preferred: project.key) else {
            throw MoveFailure("you didn't want to move it any more", isCancel: true)
        }
        self.yes = newYes
        return MoveSettled(project: question.project, asked: true, interrupting: answer == .interrupt)
    }

    var needsUser: Bool { session.state.needsAttention || session.dialogOnScreen }

    func isResting() throws -> Bool {
        if case .exited = session.state { throw MoveFailure("it has exited. Restart it first") }
        // Its CLI has quit, so nothing writes to the conversation.
        if session.isAsleep { return true }
        guard session.reachable else {
            show("Moving once its box answers. Press Return in its pane if the box has stopped", holdsKeys: false)
            return false
        }
        guard !session.isWaking, !session.submitInFlight, store.channelInbox[session.id]?.isEmpty != false,
              !store.channelUnconfirmed.values.contains(where: { $0.session == session.id }) else { return false }
        switch session.state {
        case .idle, .failed: break
        default: return false
        }
        guard !session.dialogOnScreen else { return false }
        guard session.inputIsEmpty else {
            show("Moving once you send or clear what is in its prompt", holdsKeys: false)
            return false
        }
        return true
    }

    var isAtWork: Bool {
        if session.isAsleep { return false }
        switch session.state {
        // One that has exited has nothing left to lose.
        case .idle, .failed, .exited: return false
        default: return true
        }
    }

    func interrupt() { _ = session.surface.pressKey(named: "esc") }

    func show(_ text: String, holdsKeys: Bool) {
        let next = CloudMoveProgress(text: text, holdsKeys: holdsKeys, keepsText: session.cloudMove?.keepsText == true)
        if session.cloudMove != next { session.cloudMove = next }
    }

    func currentSpec() -> LaunchSpec {
        store.keepChosenModes(session)
        return session.spec
    }

    var mode: PermissionMode? {
        guard !session.isAsleep else { return nil }
        // The footer only, as in `keepChosenModes`: words in the conversation say nothing. One that
        // isn't on screen says nothing either.
        let screen = session.surface.readViewport()
        guard PromptScreen.showsClaudePrompt(screen) else { return nil }
        return PromptScreen.claudeMode(screen.split(separator: "\n").suffix(5).joined(separator: "\n"))
    }

    func trustCloudFolder(_ folder: String, repository: Bool) async -> Bool {
        guard !store.isPhoneModeOn, store.confirmHandler != nil else { return false }
        if repository {
            return await store.confirmedUnlessCancelled("Trust this cloud repository in \(session.kind.displayName)?",
                "\(folder)\n\nThis applies to the entire repository, including its worktrees. Claude can read, edit and run files there. Project settings and hooks can run code automatically.",
                buttons: (allow: "Trust Repository", deny: "Keep on Mac"))
        }
        return await store.confirmedUnlessCancelled("Trust this cloud folder in \(session.kind.displayName)?",
            "\(folder)\n\nThe agent can read, edit and run files there. Project settings can run code automatically. Trust only a folder you recognize.",
            buttons: (allow: "Trust Folder", deny: "Keep on Mac"))
    }

    func mayRunHere(_ found: MoveTrust.Found) async -> Bool {
        await store.confirmedUnlessCancelled(CloudMoveQuestion.trustTitle(session.label), CloudMoveQuestion.trustText(found))
    }

    func endPane() async {
        await withCheckedContinuation { continuation in session.endForMove { continuation.resume() } }
    }

    func relaunch(as spec: LaunchSpec) {
        session.spec = session.spec.living(at: spec)
        store.persist()
        // The move has its box up. If that stops now, starting it again is the user's to ask for.
        if spec.isCloud { CloudSessions.startsNoBox(session.id) }
        session.cloudMove?.holdsPane = false
        session.restart()
        session.cloudMove?.holdsPane = true
    }

    func save(_ notice: String?) async -> Bool {
        if let notice { session.restoreQueue([AgentMessage(text: notice, from: nil)]) }
        return await store.persistNow()
    }
}

/// What the user is told before an agent moves.
struct CloudMoveQuestion: Sendable {
    enum Answer { case move, interrupt }

    var toBox: Bool
    var project: CloudProject
    /// Nil on the way back: only the box can say.
    var work: LocalWork?
    var sharing: [String]
    var hasOwnFolder: Bool
    var cost: CloudStart?
    var stops: [String] = []
    var isWorking = false
    var movingKind: SessionKind = .claude
    /// It can use the user's own Chrome where it is now.
    var losesChrome = false
    /// Why a yes that was given doesn't count any more.
    var again: String?

    /// Blocking: packs the work once to say exactly what goes, and why it can't when it can't.
    static func read(_ spec: LaunchSpec, sharing: [String]) throws -> CloudMoveQuestion {
        guard let root = GitInspector.query(expandTilde(spec.cwd))?.mainRoot else { throw MoveFailure("its folder isn't a git repository") }
        var project = CloudProject(root: root, name: (root as NSString).lastPathComponent)
        if spec.isCloud, let box = spec.cloudBox { project.box = CloudProject.number(of: box) }
        if case .failure(let error) = CloudTransport.plan(for: spec.living(at: CloudMove.onBox(spec, project: project, branch: nil, taken: [])), resume: true, task: nil) {
            throw MoveFailure("\(error)")
        }
        return CloudMoveQuestion(toBox: !spec.isCloud, project: project, work: spec.isCloud ? nil : try MoveParcel.work(spec.workPath),
                                 sharing: spec.isCloud ? [] : sharing, hasOwnFolder: spec.hasOwnWorktree)
    }

    func title(_ label: String) -> String { toBox ? "Move @\(label) to the cloud?" : "Move @\(label) to this Mac?" }

    var text: String {
        var lines: [String] = []
        if let again { lines.append("It is ready to move now, but \(again).") }
        if let work {
            func count(_ number: Int, _ one: String) -> String? { number > 0 ? "\(number) \(one)\(number == 1 ? "" : "s")" : nil }
            let parts = [count(work.commits, "unpushed commit"), count(work.changed, "changed file"), count(work.added, "new file")].compactMap { $0 }
            lines.append("Goes along: " + (work.branch.map { "branch \($0)" } ?? "its commit") + (parts.isEmpty ? "" : " with " + parts.joined(separator: ", "))
                + ", and the whole conversation, which can hold secrets the agent has read.")
            lines.append("Stays here: stashes, other branches and files git ignores" + (work.leftOut.isEmpty ? "" : ", and \(LeftOut.list(work.leftOut))") + ".")
        } else {
            if movingKind == .agy {
                lines.append("Antigravity sends a brief verification prompt to check the resumed conversation.")
            }
            lines.append("Its commits, uncommitted changes and whole conversation come along, into a new folder and branch here, and so do its stashes and other unpushed branches, as branches. Files git ignores stay on the box.")
            lines.append("Code and a conversation from the box will then run on this Mac, with your files and sign-ins in reach. "
                + "It may do no more without asking than it could here before, or than your own new agents can.")
            lines.append("Tako asks again if files that the agent or git loads or runs by itself aren't what this Mac has, or if a command in your settings could run such a file. \(Self.notFollowed)")
        }
        lines.append("Commands and dev servers it has running, and subagents that haven't finished, end here and don't come along."
            + (stops.isEmpty ? "" : " Now that is \(stops.joined(separator: " and "))."))
        if !sharing.isEmpty {
            lines.append("\(sharing.joined(separator: " and ")) \(sharing.count == 1 ? "works" : "work") in the same folder. A copy of all uncommitted changes there goes along, "
                + "and from then on the two no longer see each other's changes.")
        }
        if !toBox, !hasOwnFolder { lines.append("It shares the box's main folder, so a copy of what other agents changed there comes along too.") }
        if losesChrome {
            lines.append(toBox ? "It can't use your own Chrome from the box, unless you let it there from its card."
                : "Its helper in your own Chrome closes.")
        }
        if toBox {
            lines.append("Tako installs dependencies on the box for supported Node, Python, Go and Rust projects. Install scripts can run code and access credentials there. Only move projects you trust.")
            lines.append("Its folder here stays as it is. Tako removes temporary env files when the tab closes and checks saved agent logins before stopping the box. Offline cleanup may fail. History and older snapshots can remain.")
            if movingKind == .agy {
                lines.append("Antigravity needs a sign-in on the box and sends a brief verification prompt to resume the conversation.")
            }
        }
        if let cost { lines.append(cost.note) }
        return lines.joined(separator: "\n\n")
    }

    static func trustTitle(_ label: String) -> String { "Start @\(label) on this Mac with files from its box?" }

    private static let notFollowed = "It can't see what those files, or your skills and plugins, call in turn."

    /// The names come from the box, so they are shown as plain text. The question scrolls: what matters most
    /// comes first and short, and all of it at the end.
    static func trustText(_ found: MoveTrust.Found) -> String {
        var whole: [String] = []
        func list(_ all: [String], _ what: String) -> String {
            let lines = all.map(BoxText.printable), most = 12, longest = 100
            if lines.count > most || lines.contains(where: { $0.count > longest }) { whole.append("Every \(what), in full:\n\n" + lines.joined(separator: "\n")) }
            // The end of a path says more than its middle.
            let short = lines.prefix(most).map { $0.count > longest ? $0.prefix(longest / 2 - 1) + "…" + $0.suffix(longest / 2) : $0 }
            return short.joined(separator: "\n") + (lines.count > most ? "\nand \(lines.count - most) more, which are listed at the end" : "")
        }
        var parts: [String] = []
        if !found.files.isEmpty {
            parts.append("Your agent or git follows, loads or runs these by itself, as you and without asking, and they aren't what this Mac has:\n\n" + list(MoveTrust.byRisk(found.files), "file"))
        }
        if !found.commands.isEmpty {
            // One of the user's own can have a key in it, which needn't be on the screen.
            let shown = found.commands.map { CarrySecrets.added(Data($0.utf8)) == nil ? $0 : ($0.split(separator: " ").first ?? "") + " … (holds a secret)" }
            parts.append("Your settings run these by themselves. Files in the project aren't what this Mac has, and Tako can't tell whether these commands would run one:\n\n" + list(shown, "command"))
        }
        parts.append("\(notFollowed.replacingOccurrences(of: "It can't", with: "Tako can't")) Allow only what you know. Otherwise the agent stays on its box, where you can look at them.")
        return (parts + whole).joined(separator: "\n\n")
    }

    @MainActor
    static func ask(_ question: CloudMoveQuestion, label: String, then: @escaping @MainActor (Answer?) -> Void) {
        let alert = NSAlert()
        alert.messageText = question.title(label)
        alert.informativeText = question.text
        alert.addButton(withTitle: question.isWorking ? "Move When the Turn Ends" : "Move")
        if question.isWorking { alert.addButton(withTitle: "Interrupt and Move") }
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        presentAlert(alert, in: nil) { response in
            switch response {
            case .alertFirstButtonReturn: then(.move)
            case .alertSecondButtonReturn where question.isWorking: then(.interrupt)
            default: then(nil)
            }
        }
    }
}

/// The card menu's items for moving an agent between this Mac and its project's box.
struct CloudMoveItems: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject private var cloud = CloudAvailability.shared

    var body: some View {
        if let store = session.store, session.kind.isAgent, !session.isSumi, !session.isChromeHelper {
            Button("Move to Cloud…") { store.requestCloudMove(session, toCloud: true) }
                .disabled(!SessionStore.canOfferMove(session, toCloud: true, connected: cloud.canMove))
            Button("Move to This Mac…") { store.requestCloudMove(session, toCloud: false) }
                .disabled(!SessionStore.canOfferMove(session, toCloud: false, connected: cloud.canMove))
            if session.cloudMove != nil {
                Button("Stop Moving") { store.cloudMoves[session.id]?.cancel() }
                    .disabled(store.cloudMoves[session.id]?.canCancel != true)
            }
        }
    }
}
