import AppKit
import SwiftUI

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

    /// Claude only: Codex asks which folder to use when a conversation comes from another one, and
    /// agy hasn't been shown to find a copied conversation. Never a cloud agent's helper: it is there
    /// for the Chrome on this Mac.
    static func canMoveBetweenMachines(_ session: TerminalSession) -> Bool {
        session.kind == .claude && !session.isSumi && !session.isChromeHelper && session.spec.agentSessionId.map(isSafeIdentifier) == true
    }

    /// Waiting for an answer, on its way already, or gone.
    static func mayMoveNow(_ session: TerminalSession) -> Bool {
        if case .exited = session.state { return false }
        return canMoveBetweenMachines(session) && session.cloudMove == nil && !session.isMoving && !session.isWaking && !session.state.needsAttention
    }

    // MARK: - Asking

    func requestCloudMove(_ session: TerminalSession) {
        guard Self.mayMoveNow(session), cloudMoves[session.id] == nil, !isMoveCutOff(session.id) else { NSSound.beep(); return }
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            do {
                guard let (question, answer, yes) = try await self.askToMove(session) else { return }
                self.startCloudMove(session, project: question.project, interrupting: answer == .interrupt, yes: yes)
            } catch {
                let why = "\(error)"
                self.report(UserFacingError(headline: "@\(session.label) can't move now.", detail: MoveFailure.sentence(why)))
            }
        }
    }

    /// Reads what would go, off the main thread, finds the box it would go to, and asks with that
    /// box's price. Nil at a no. `again`: why the user is asked once more.
    func askToMove(_ session: TerminalSession, again: String? = nil) async throws -> (CloudMoveQuestion, CloudMoveQuestion.Answer, MoveYes)? {
        let spec = session.spec
        let sharing = sessions.filter { $0 !== session && $0.kind.isAgent && !$0.spec.isCloud && $0.spec.workPath == spec.workPath }.map { "@" + $0.label }
        var question = try await Task.detached { try CloudMoveQuestion.read(spec, sharing: sharing) }.value
        // The box a new agent would get, with the question a new one would ask when all are full.
        let placed = Date()
        if question.toBox {
            guard let place = await place(spec) else { return nil }
            question.project.box = CloudProject.number(of: place.slot.key)
            if let note = place.note { session.record(.note, note) }
        }
        question.cost = await Self.cost(of: question.project)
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
        if isCopy, json["hook_event_name"] as? String == "SessionStart", json["session_id"] as? String == move.record.old.agentSessionId {
            move.reportedIn()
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
            guard let place = await store.place(session.spec) else { throw MoveFailure("its project has no box for it any more") }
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
        guard let (question, answer, newYes) = try await store.askToMove(session, again: why) else {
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
            lines.append("Its commits, uncommitted changes and whole conversation come along, into a new folder and branch here, and so do its stashes and other unpushed branches, as branches. Files git ignores stay on the box.")
            lines.append("Code and a conversation from the box will then run on this Mac, with your files and sign-ins in reach. "
                + "It may do no more without asking than it could here before, or than your own new agents can.")
            lines.append("Tako asks again if files that Claude or git loads or runs by itself aren't what this Mac has, or if a command in your settings could run such a file. \(Self.notFollowed)")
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
        if toBox { lines.append("Its folder here stays as it is.") }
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
            parts.append("Claude or git follows, loads or runs these by itself, as you and without asking, and they aren't what this Mac has:\n\n" + list(MoveTrust.byRisk(found.files), "file"))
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

    var body: some View {
        if let store = session.store, SessionStore.canMoveBetweenMachines(session) {
            if session.cloudMove != nil {
                Button("Stop Moving") { store.cloudMoves[session.id]?.cancel() }
                    .disabled(store.cloudMoves[session.id]?.canCancel != true)
            } else if session.spec.isCloud {
                Button("Move to This Mac…") { store.requestCloudMove(session) }
                    .disabled(!SessionStore.mayMoveNow(session))
            } else if CloudAvailability.shared.hasKey || CloudSettings.anyCloud {
                Button("Move to Cloud…") { store.requestCloudMove(session) }
                    .disabled(!SessionStore.mayMoveNow(session))
                    .help("Continue this agent on the project's cloud box, with its conversation and its work")
            }
        }
    }
}
