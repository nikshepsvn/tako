import AppKit
import Combine

/// The set of sessions, which one is shown, and the rules that connect signals to sessions.
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [TerminalSession] = []
    @Published private(set) var launchingCount = 0
    @Published var selectedID: UUID?
    @Published private(set) var layout: LayoutMode = LayoutMode(rawValue: UserDefaults.standard.string(forKey: "layout") ?? "") ?? .focus

    /// Called when a session's surface view is created or replaced, so the window can mount it.
    var onSurfaceChange: ((TerminalSession) -> Void)?
    /// Called whenever the visible set, layout, or focused session changes.
    var onArrangementChange: (() -> Void)?
    /// Sumi set the grid's tiles; the canvas adopts the shape as if the user had.
    var onArrangeTiles: ((LayoutNode) -> Void)?
    /// Sumi is between being asked for and its session existing; one start at a time.
    var sumiStarting = false
    /// Phone Mode was switched on while Sumi was still launching; Remote Control opens once it exists.
    var remoteControlWhenSumiUp = false
    /// When Phone Mode last restarted a Sumi that quit, to stop retrying one that can't start.
    var sumiRestarts: [Date] = []
    /// Something asked for Sumi (e.g. the switcher); the window opens its panel.
    var onShowSumi: (() -> Void)?
    /// A detached session was chosen; the window brings its own window forward.
    var onShowDetached: ((TerminalSession) -> Void)?
    /// Pop a tile out into its own window, or put it back in the canvas (Sumi asks).
    var onDetach: ((TerminalSession) -> Void)?
    var onReattach: ((TerminalSession) -> Void)?
    /// Terminals Sumi waits on, each with the note it left for when that one finishes.
    var sumiWatches: [UUID: String] = [:] { didSet { if sumiWatches != oldValue { deskChanged() } } }
    var sumiDigest = SumiDigest() { didSet { if sumiDigest != oldValue { deskChanged() } } }
    /// The closing message Sumi last heard from each agent, so the same one isn't told twice.
    var sumiHeard: [UUID: (reply: String, count: Int)] = [:]
    /// Reads the diff a finish report carries. Blocking; called off the main thread.
    var readFinishDiff: @Sendable (LaunchSpec) -> DiffStat? = { WorkspaceStats.shared.reading(.init($0), fresh: true).diff }
    var sumiConsent = SumiConsent()
    /// Folder trust for Sumi's agents, asked once per folder (SessionStore+Startup).
    let startupGate = StartupGate()
    /// Agents on their way to a cloud box or back.
    var cloudMoves: [UUID: CloudMove] = [:]
    /// Moves the last run of Tako was cut off in, until their agents are back.
    var movesCutOff: [MoveRecord] = []
    /// Agents the user closed while they moved.
    var closingAfterMove: Set<UUID> = []
    /// Sumi's plan, memory and learned approvals (SumiBrain), on disk beside the sessions.
    lazy var sumiBrain = SumiBrain(directory: persists ? ControlPaths.supportDirectory : nil)
    var sumiDigestRetryScheduled = false
    var deskSaveScheduled = false
    /// Phone Mode is on because it was when Tako quit; the sidebar says so until it is turned off.
    @Published var phoneModeCameBack = false
    /// Tako Link: friends' Takos on this network, whose Sumis talk to this one (SessionStore+Link).
    lazy var link = TakoLink(directory: persists ? ControlPaths.supportDirectory : nil)
    /// What Sumi opened in the last few seconds (see showOpenedBySumi).
    var sumiOpened: [(id: UUID, at: Date)] = []
    var overlapWatch = OverlapWatch()
    /// Worker agents' waits, team boards and notification limits (SessionStore+AgentTools).
    var agentTools = AgentToolsState()
    /// The team boards' claims, readable off main by the hook listener (SessionStore+ClaimAdvice).
    nonisolated let claimIndex = ClaimIndex()
    /// Which agents reached their prompt and which keep exiting soon after starting (SessionStore+Health).
    var startupHealth = StartupHealth()
    /// Called when a session's status changes. It can change which tiles show (grid hides exited
    /// sessions) and their chrome, but must not pull keyboard focus away from where the user is.
    var onStatusChange: (() -> Void)?
    var onRemove: ((TerminalSession) -> Void)?
    var onSearchUpdate: ((TerminalSession, Int?, Int?, Bool) -> Void)?
    var onMentionRequest: ((TerminalSession) -> Void)?
    /// The inspector's "Archive Worktree": the window asks about anything at risk, then removes it.
    var onArchiveRequest: ((TerminalSession) -> Void)?

    /// Most recently selected first; split view shows the top two.
    private var recent: [UUID] = []
    /// The user's arrangement of tiles (by dragging); sessions not in it follow in creation order.
    private var tileOrder: [UUID] = (UserDefaults.standard.stringArray(forKey: "tileOrder") ?? []).compactMap(UUID.init)
    @Published var inspectorTab: InspectorTab = .changes
    /// A turn the Changes tab should open on (set from the Activity tab's turn list).
    @Published var reviewTurn: Int?

    /// "2 agents waiting · 3 working" under the window title.
    var windowSubtitle: String {
        var parts: [String] = []
        if attentionCount > 0 { parts.append("\(attentionCount) waiting") }
        let working = sessions.filter { $0.state == .working }.count
        if working > 0 { parts.append("\(working) working") }
        if reviewCount > 0 { parts.append("\(reviewCount) to review") }
        if parts.isEmpty { parts.append(sessions.isEmpty ? "No terminals" : "\(sessions.count) terminal\(sessions.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    /// Shown once by the window, then cleared once it has been shown.
    @Published var lastError: UserFacingError?
    /// Agents closed recently, newest first, so a closed conversation is one click from coming back.
    @Published var recentlyClosed: [LaunchSpec] = []
    /// Entries of closed.json this build can't read, written back with every save.
    var unreadableClosed: [Data] = []
    /// Closed sessions being reopened right now.
    var reopening: Set<UUID> = []
    /// Conversations being resumed by id right now, so two asks never open one twice.
    var resuming: Set<String> = []
    /// The last run's sessions on their way back (SessionStore+Restore).
    var restoration = Restoration()
    /// Agents whose turn the last quit cut off and nobody has continued since; the sidebar offers to.
    @Published var interrupted: Set<UUID> = []
    /// Marks as last handed to disk, so an unchanged set isn't written again.
    var savedMarks = RestartState()
    var marksWork: DispatchWorkItem?
    /// Called when an agent begins starting, so its screen is watched closely until it is ready.
    var onAgentStarting: (() -> Void)?
    /// Runs one step of every `awaitStartup` under way, by the wait's id.
    var startupWaits: [UUID: () -> Void] = [:]
    /// `ht quit`: quits Tako the way the menu does, without asking again.
    var onQuit: (() -> Void)?
    /// Serializes checkpoint captures within a repository, so turns stay ordered, while separate
    /// repositories snapshot in parallel.
    var checkpointQueues: [String: DispatchQueue] = [:]
    let pruneQueue = DispatchQueue(label: "dev.tako.checkpoints.prune", qos: .utility)
    private var layoutBeforeZoom: LayoutMode?

    /// Account-wide usage windows, from the most recent statusLine report of any Claude session.
    @Published var rateLimits: RateLimits?
    /// The same for Codex, from the session log of the most recent Codex turn.
    @Published var codexRateLimits: RateLimits?
    /// agy's quota (`agy usage`), read after each of its turns.
    @Published var agyRateLimits: RateLimits?
    /// Usage windows per account ("claude/work", "codex/default"), so the Accounts window can
    /// show which account still has room.
    @Published var accountLimits: [String: RateLimits] = [:]
    /// Whose readings those are, and from when each account's logs count.
    var usageOwners = UsageOwners()
    /// Who an account is signed in as. Previews and tests look at no real sign-in.
    var whoIsSignedIn: @Sendable (AgentAccount) -> String? = { AccountStore.signedInEmail($0) }
    var ownerWatch: AnyCancellable?
    /// Every account with its usage, for an accounts screen.
    lazy var accountUsages = AccountUsages(store: self)
    /// Set while Phone Mode is on (SessionStore+PhoneMode). Never persisted: quitting turns it off.
    @Published var phoneModeSince: Date? { didSet { if phoneModeSince != oldValue { deskChanged() } } }
    /// Labels of closed user-named terminals, kept from agents for an hour so messages meant for
    /// them can't be captured by a rename.
    private var reservedLabels: [String: Date] = [:]
    var launchLabels = SessionLabelReservations()
    var approvals: [UUID: PendingApproval] = [:]
    /// Permission requests that arrived while another was held (parallel tools, subagents): each
    /// is held in turn once the one before it is answered.
    var queuedApprovals: [UUID: [(approval: PendingApproval, json: [String: Any])]] = [:]
    /// Codex sessions' own app-servers, which Tako follows as a second client.
    var codexServers: [UUID: CodexAppServer] = [:]
    /// The app-server request behind each approval a session holds or has in line, so the
    /// terminal answering it clears Tako's.
    var codexHeldRequests: [UUID: [(request: CodexAppServer.RequestID, approval: UUID)]] = [:]
    /// Channel delivery (opt-in): each Claude session's MCP server long-polls for messages
    /// (SessionStore+Channel). Touched on the main actor only.
    var channelWaiters: [UUID: ControlServer.Reply] = [:]
    var channelInbox: [UUID: [AgentMessage]] = [:]
    var channelLastSeen: [UUID: Date] = [:]
    /// Identifies the waiter a timeout belongs to, so an old timer can't end a newer long-poll.
    var channelWaiterTokens: [UUID: UUID] = [:]
    /// Sessions whose poller acknowledges what it wrote to Claude (an `ht` new enough to).
    var channelConfirming: Set<UUID> = []
    /// Handed to a confirming poller and not yet acknowledged, by message id.
    var channelUnconfirmed: [String: (session: UUID, message: AgentMessage)] = [:]

    nonisolated static var channelsEnabled: Bool {
        get { channelsEnabledOverride ?? UserDefaults.standard.bool(forKey: "channels") }
        set { UserDefaults.standard.set(newValue, forKey: "channels") }
    }
    /// Tests turn channels on without writing the setting (the test host shares the app's defaults).
    nonisolated(unsafe) static var channelsEnabledOverride: Bool?
    /// Shows an in-app confirmation; set by the window controller.
    var confirmHandler: ((String, String, @escaping (Bool) -> Void) -> Void)?

    private var childCancellables: [UUID: AnyCancellable] = [:]
    /// Sessions that said they are changing since the store last compared them.
    private var changedChildren: Set<UUID> = []
    private var outlines: [UUID: SessionOutline] = [:]
    private var persistWork: DispatchWorkItem?
    let notifier = AttentionNotifier()
    /// Receipts for queued messages, gathered per sender.
    var messageReceipts = MessageReceipts()
    /// Each agent's sent messages and what became of them, for its Activity tab.
    let sentMessages = SentMessageLog()
    /// Which terminal each agent means by a label, and how fast it writes (SessionStore+Messaging).
    var addressBook = AddressBook()
    /// While the last run's messages are put back, and once this one is quitting, nothing is written.
    var messagesFrozen = false
    /// Messages for sessions that aren't back yet, kept until they are.
    var messagesHeld: [SavedMessages.Item] = []
    /// Told of every turn whose result stands (TurnTracking).
    var onTurnSettled: [(TerminalSession, TurnResult) -> Void] = []
    /// The helpers that work in the user's Chrome for cloud agents.
    private(set) lazy var chromeHelpers = ChromeHelpers(store: self)
    /// Previews and tests post no banners.
    private(set) var notifiesUser = true
    /// Previews and tests write nothing to disk: the test host shares the app's support folder.
    private(set) var persists = true
    /// Where sessions.json, closed.json and restart-state.json live.
    private(set) var stateDirectory = ControlPaths.supportDirectory

    init() {}

    #if DEBUG
    /// Inert fixtures for native previews and visual QA. No processes, persistence, or hooks.
    init(previewSessions: [TerminalSession], previewLayout: LayoutMode = .grid) {
        sessions = previewSessions
        layout = previewLayout
        notifiesUser = false
        persists = false
        whoIsSignedIn = { _ in nil }
        tileOrder = []
        selectedID = previewSessions.first?.id
        recent = previewSessions.map(\.id)
        for session in previewSessions { outlines[session.id] = SessionOutline(session) }
    }

    /// A store that loads and saves in `directory`, for tests of restoring.
    init(savedIn directory: URL) {
        layout = .grid
        notifiesUser = false
        stateDirectory = directory
        whoIsSignedIn = { _ in nil }
        tileOrder = []
    }
    #endif

    var selected: TerminalSession? { sessions.first { $0.id == selectedID } }

    /// Sessions on screen for the current layout, in a stable (creation) order so tiles don't
    /// jump around as states change.
    var visibleIDs: [UUID] {
        // While the last run's sessions come back, only the first one shows. Laid out half full,
        // split and grid would drop the missing tiles from the saved arrangement for good.
        if restoration.isUnderWay { return selectedID.map { [$0] } ?? [] }
        switch layout {
        case .focus:
            // A detached session shows in its own window; the canvas falls back to one it holds.
            guard let selected, selected.isDetached else { return selectedID.map { [$0] } ?? [] }
            let onCanvas = sessions.filter { !$0.isMinimized && !$0.isSumi && !$0.isDetached }
            let ids = Set(onCanvas.map(\.id))
            return (recent.first { ids.contains($0) } ?? onCanvas.first?.id).map { [$0] } ?? []
        case .split:
            let hidden = Set(sessions.filter { $0.isMinimized || $0.isSumi || $0.isDetached }.map(\.id))
            let pair = Set(recent.filter { !hidden.contains($0) }.prefix(2))
            return arranged(sessions.filter { pair.contains($0.id) }).map(\.id)
        case .grid:
            // Servers live in the strip below the canvas unless pinned or selected; minimized
            // sessions wait on the shelf. Sumi answers in the sidebar's box instead, and
            // detached sessions in their own windows.
            return arranged(sessions.filter { session in
                (session.kind != .server || session.pinnedToGrid || session.id == selectedID)
                    && (!isExited(session) || session.id == selectedID)
                    && !session.isMinimized && !session.isSumi && !session.isDetached
            }).map(\.id)
        }
    }

    /// Tiles in the user's order; anything they never moved keeps creation order after it.
    private func arranged(_ list: [TerminalSession]) -> [TerminalSession] {
        var rank: [UUID: Int] = [:]
        for (index, id) in tileOrder.enumerated() where rank[id] == nil { rank[id] = index }
        return list.enumerated()
            .sorted { (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset) }
            .map(\.element)
    }

    /// Records a drag: `visible` is the new on-screen order.
    func setTileOrder(_ visible: [UUID]) {
        let placed = Set(visible)
        let alive = Set(knownSpecs.map(\.id))
        tileOrder = (visible + tileOrder.filter { !placed.contains($0) }).filter(alive.contains)
        UserDefaults.standard.set(tileOrder.map(\.uuidString), forKey: "tileOrder")
        onArrangementChange?()
    }

    /// Parks a session on the shelf (or brings it back). Minimizing the focused tile moves focus
    /// to the next one on screen.
    func setMinimized(_ session: TerminalSession, _ minimized: Bool) {
        guard session.isMinimized != minimized else { return }
        session.spec.minimized = minimized ? true : nil
        persist()
        if minimized, selectedID == session.id {
            // Focus shows only the selection, so there may be nothing else on screen: fall back
            // like close does, to a session the canvas holds.
            let next = visibleIDs.first { $0 != session.id }.flatMap { id in sessions.first { $0.id == id } }
                ?? sessions.last { $0.id != session.id && !$0.isSumi && !$0.isMinimized && !$0.isDetached }
            select(next)
        } else {
            onArrangementChange?()
        }
    }

    private func isExited(_ session: TerminalSession) -> Bool {
        if case .exited = session.state { return true }
        return false
    }

    func setLayout(_ mode: LayoutMode) {
        layoutBeforeZoom = nil
        guard layout != mode else { return }
        layout = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "layout")
        onArrangementChange?()
    }

    /// Zoom a tile to fill the window, or return to the layout it came from.
    func toggleZoom(_ id: UUID? = nil) {
        if layout == .focus, let previous = layoutBeforeZoom {
            layoutBeforeZoom = nil
            layout = previous
        } else if layout != .focus {
            layoutBeforeZoom = layout
            layout = .focus
        }
        if let id, let session = sessions.first(where: { $0.id == id }) { select(session) } else { onArrangementChange?() }
    }

    /// Sidebar order: needs-you first, then by creation.
    var grouped: [(title: String, sessions: [TerminalSession])] {
        let sorted = sessions.sorted {
            ($0.state.groupRank, $0.spec.createdAt) < ($1.state.groupRank, $1.spec.createdAt)
        }
        var groups: [(String, [TerminalSession])] = []
        for session in sorted {
            let title = session.state.groupTitle
            if let last = groups.last, last.0 == title {
                groups[groups.count - 1].1.append(session)
            } else {
                groups.append((title, [session]))
            }
        }
        return groups.map { (title: $0.0, sessions: $0.1) }
    }

    var attentionCount: Int { sessions.filter { $0.state.needsAttention }.count }
    var reviewCount: Int { sessions.filter(\.readyForReview).count }

    /// Creation order everywhere: positions never shift when states change, so muscle memory
    /// (⌘1–9, where a card sits) stays valid. Attention is shown, not sorted.
    var orderedSessions: [TerminalSession] { sessions }

    /// Agents grouped by repository (worktrees join their main repo), in creation order.
    var projects: [(name: String, agents: [TerminalSession])] {
        var order: [String] = []
        var groups: [String: [TerminalSession]] = [:]
        for session in sessions where session.kind.isAgent && !session.isSumi && !session.isChromeHelper {
            let name = session.git?.project ?? "Scratch"
            if groups[name] == nil { order.append(name) }
            groups[name, default: []].append(session)
        }
        return order.map { (name: $0, agents: groups[$0] ?? []) }
    }

    var utilities: [TerminalSession] { sessions.filter { !$0.kind.isAgent && $0.kind != .browser } }

    /// Browsers an agent owns sit under it in the sidebar; the rest get their own section.
    func browsers(ownedBy agent: TerminalSession) -> [TerminalSession] {
        sessions.filter { $0.kind == .browser && $0.spec.owner == agent.id }
    }

    /// Dev servers Tako started for an agent's workspace (`.tako.json` "dev"). They serve
    /// that worktree only, so they close with the agent.
    func servers(ownedBy agent: TerminalSession) -> [TerminalSession] {
        sessions.filter { $0.kind == .server && $0.spec.owner == agent.id }
    }

    /// Sumi has no sidebar row, so its browsers are loose too.
    var looseBrowsers: [TerminalSession] {
        let agents = Set(sessions.filter { $0.kind.isAgent && !$0.isSumi }.map(\.id))
        return sessions.filter { $0.kind == .browser && !($0.spec.owner.map(agents.contains) ?? false) }
    }

    // MARK: - Child changes

    /// Rows observe their own session, so the store only re-publishes when something its own
    /// views read (grouping, ordering, counts, the attention queue) actually changed. Coalesced:
    /// a poll that touches every session costs one comparison, not one re-render per property. Only
    /// the sessions that changed are compared; which ones there are, `sessions` publishes itself.
    private func childWillChange(_ id: UUID) {
        let queued = !changedChildren.isEmpty
        changedChildren.insert(id)
        guard !queued else { return }
        // objectWillChange fires before the value lands; compare once it has.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let changed = self.changedChildren
                self.changedChildren = []
                self.marksMayHaveChanged()
                var differs = false
                for session in self.sessions where changed.contains(session.id) {
                    let outline = SessionOutline(session)
                    if self.outlines.updateValue(outline, forKey: session.id) != outline { differs = true }
                }
                if differs { self.objectWillChange.send() }
            }
        }
    }

    // MARK: - Lifecycle

    /// Shells, servers and browsers, which need nothing looked up first. An agent goes through
    /// `launch`: its workspace and project settings take Git, which never runs on the main thread.
    @discardableResult
    func create(_ spec: LaunchSpec, select: Bool = true) -> TerminalSession {
        assert(!spec.kind.isAgent, "agents start through launch")
        return finishLaunch(PreparedSessionLaunch(spec: labeled(spec), config: nil, error: nil), resume: false, select: select, task: nil)
    }

    /// Agents suspend while Git and workspace setup run on one background queue.
    /// Reserve addresses before suspending so a simultaneous launch or rename cannot take them.
    @discardableResult
    func launch(_ spec: LaunchSpec, resume: Bool = false, select: Bool = true, worktree: Bool = false,
                isolateIfPossible: Bool = false, task: String? = nil) async -> TerminalSession {
        var spec = labeled(spec, resume: resume)
        spec.label = launchLabels.reserve(spec.label, for: spec.id, occupied: labelsInUse(excluding: spec.id, formerToo: !resume))
        launchingCount += 1
        defer {
            launchLabels.release(spec.id)
            launchingCount -= 1
        }
        let prepared = await SessionLaunchPreparation.prepare(spec, resume: resume, worktree: worktree,
                                                             isolateIfPossible: isolateIfPossible)
        if !resume, prepared.spec.isCloud { return await finishOnBox(prepared) { finishLaunch($0, resume: false, select: select, task: task) } }
        return finishLaunch(prepared, resume: resume, select: select, task: task)
    }

    /// `launch` for one of several agents on the same task: nothing starts without a folder of its own.
    func launchRacer(_ spec: LaunchSpec, select: Bool, task: String) async -> Result<TerminalSession, RaceRefusal> {
        var spec = labeled(spec)
        spec.label = launchLabels.reserve(spec.label, for: spec.id, occupied: labelsInUse(excluding: spec.id, formerToo: true))
        launchingCount += 1
        defer {
            launchLabels.release(spec.id)
            launchingCount -= 1
        }
        let prepared = await SessionLaunchPreparation.prepare(spec, worktree: true)
        guard prepared.spec.hasOwnWorktree else { return .failure(RaceRefusal(why: prepared.isolationFailure ?? "no worktree was made")) }
        if prepared.spec.isCloud { return .success(await finishOnBox(prepared) { finishLaunch($0, resume: false, select: select, task: task) }) }
        return .success(finishLaunch(prepared, resume: false, select: select, task: task))
    }

    private func labeled(_ original: LaunchSpec, resume: Bool = false) -> LaunchSpec {
        var spec = original
        // The user decides who is called what, also over a name another terminal had before.
        if !resume, spec.labelSource == .user { releaseFormerLabel(spec.label, except: spec.id) }
        // Unnamed agents, shells and browsers get a short name (alpha, bravo…) that stays put, so
        // it's quick to refer to; the task shows as the summary instead.
        if spec.label.isEmpty, spec.kind != .server {
            spec.label = nextPhoneticLabel(excluding: spec.id)
            spec.labelSource = .user
            return spec
        }
        spec.label = uniqueLabel(spec.label.isEmpty ? defaultLabel(for: spec) : spec.label, excluding: spec.id, formerToo: !resume)
        return spec
    }

    /// Recreates one session of the last run, in its old place in the list.
    func createRestored(_ prepared: PreparedSessionLaunch) -> TerminalSession {
        // Only around this one: a cloud agent the user starts meanwhile may start its box.
        CloudSessions.restoring = true
        defer { CloudSessions.restoring = false }
        launchLabels.release(prepared.spec.id)
        return finishLaunch(prepared, resume: true, select: false, task: nil)
    }

    private func finishLaunch(_ prepared: PreparedSessionLaunch, resume: Bool, select: Bool, task: String?) -> TerminalSession {
        var spec = prepared.spec
        if let error = prepared.error { lastError = error }
        // Port reservation stays on the main actor, beside session insertion: overlapping
        // preparations can never assign the same workspace port.
        // Settled once and saved, "default" included; resumed agents keep theirs.
        if spec.kind.isAgent, !resume {
            spec.account = AccountStore.shared.startingID(chosen: spec.account, project: prepared.projectAccount, kind: spec.kind)
        }
        // Sessions still to be restored keep their ports: they count as taken already.
        let others = knownSpecs.filter { $0.id != spec.id }
        if spec.kind.isAgent, spec.isWorktree {
            spec.portSlot = PortSlots.assign(current: spec.portSlot, taken: Set(others.compactMap(\.portSlot)))
        }
        if spec.kind.isAgent, spec.port == nil, let config = prepared.config {
            // Other agents' port ranges are theirs, so a dev server port never lands in one.
            let ranges = others.compactMap(\.portSlot).flatMap(PortSlots.range)
            spec.port = Ports.allocate(config: config, taken: Set(others.compactMap(\.port) + ranges))
        }
        // The first task is what the session was for; a resumed one keeps it.
        if let task, !task.isEmpty, spec.memory?.task == nil {
            spec.memory = spec.memory ?? SessionMemory()
            spec.memory?.task = String(sanitizeMessage(task).prefix(MessageLimit.characters))
        }
        recordWorktree(spec)
        let session = TerminalSession(spec: spec, resume: resume, task: task.map { typedTask(sanitizeMessage($0), for: spec.id) })
        if let task, !task.isEmpty { session.record(.prompt, task) }
        session.store = self
        if let task, !task.isEmpty { oweTurn(session, for: TurnTracker.launchTask) }
        sessions.insert(session, at: restoration.position(of: session.id, among: sessions.map(\.id)))
        if session.kind.isAgent, !session.isSumi { FirstRun.noteAgentStarted() }
        childCancellables[session.id] = session.objectWillChange.sink { [weak self, id = session.id] _ in
            self?.childWillChange(id)
        }
        onSurfaceChange?(session)
        if select { self.select(session) }
        persist()
        if session.kind.isAgent, session.state == .starting { onAgentStarting?() }
        if !resume { startDevServerIfConfigured(for: session, config: prepared.config) } else { loadTurns(session) }
        if resume { returnToDesk(session) }
        if !resume { recordAgentStart(session, restarted: false) }
        // Claude copies `.worktreeinclude` files into its own worktrees.
        if !resume, spec.kind != .claude, spec.isWorktree { warmWorktree(session) }
        // Without a prompt hook (Codex), an agent started with a task never rests before its
        // first turn, so that turn's start is recorded here.
        if spec.kind.adapter?.reportsPrompts == false, !resume, let task, !task.isEmpty {
            checkpoint(session, phase: .start, prompt: task)
            session.turnOpenedByGuess = true
        }
        return session
    }

    /// A project's `.tako.json` "dev" command runs next to each new agent workspace, on the
    /// agent's own port.
    private func startDevServerIfConfigured(for agent: TerminalSession, config: ProjectConfig?) {
        guard agent.kind.isAgent, agent.spec.isWorktree,
              let port = agent.spec.port else { return }
        let path = agent.spec.workPath
        Workspaces.whenReady(path) { [weak self] in
            guard let self, self.sessions.contains(where: { $0.id == agent.id }) else { return }
            Task { @MainActor [weak self, weak agent] in
                let config = await SessionLaunchPreparation.configuration(for: path, fallback: config)
                guard let self, let agent, self.sessions.contains(where: { $0.id == agent.id }),
                      let config, let dev = config.dev else { return }
                var command = dev.replacingOccurrences(of: "$PORT", with: String(port))
                if let setup = config.setup { command = "\(setup) && \(command)" }
                var server = LaunchSpec(label: "\(agent.label)-dev", kind: .server, cwd: path, command: command)
                server.labelSource = .auto
                server.port = port
                server.owner = agent.id
                self.create(server, select: false)
            }
        }
    }

    func close(_ session: TerminalSession) {
        if session.spec.cloudLoginScript != nil { finishMoveLogin(session.id, signedIn: false) }
        // A move ends first: closed in the middle, it could leave its copy running.
        guard cloudMoves[session.id] == nil else { return closeAfterMove(session) }
        // An agent's browsers are its tools: left behind they'd become loose tiles, each holding
        // a Chromium renderer.
        // Its workspace's dev server goes too: restored without it, it would hold the port forever.
        if session.kind.isAgent { (browsers(ownedBy: session) + servers(ownedBy: session)).forEach(close) }
        chromeHelpers.sessionClosed(session)
        dropAllApprovals(for: session)
        delegatedChildGone(session, .closed)
        messagesDropped(from: session, reason: "@\(session.label) was closed")
        rememberClosed(session)
        if session.spec.labelSource == .user || session.spec.labelSource == nil {
            reservedLabels[session.label] = Date()
        }
        // Its events stop with the process, so a watch or handoff ends here, told to Sumi.
        let sumiHears = sumi.map { $0.id != session.id && !$0.isExitedProcess } ?? false
        if sumiWatches.removeValue(forKey: session.id) != nil, sumiHears {
            addToSumiDigest(SumiEvent(label: session.label, kind: .exited))
        }
        if session.delegation != nil {
            session.delegation = nil
            if sumiHears { addToSumiDigest(SumiEvent(label: session.label, kind: .stoppedHandling("it was closed"))) }
        }
        session.terminate()
        keepTyped("", of: session)
        // A sign-in terminal, done with.
        if session.spec.accountKind != nil { checkOwners() }
        CloudSessions.active?.sessionClosed(session.spec)
        collectWorktree(afterClosing: session.spec)
        codexServers.removeValue(forKey: session.id)?.close()
        codexHeldRequests[session.id] = nil
        sessions.removeAll { $0.id == session.id }
        forgetOverlaps(with: session)
        agentToolsSessionClosed(session)
        startupHealth.forget(session.id)
        // Reopened, it comes back under the same id: nothing said about it before holds then.
        sumiConsent.forget(prefix: "\(session.id)|")
        sumiHeard[session.id] = nil
        interrupted.remove(session.id)
        childCancellables[session.id] = nil
        outlines[session.id] = nil
        addressBook.forget(session.id)
        recent.removeAll { $0 == session.id }
        onRemove?(session)
        // Next in view, so closing a tile never brings back one the shelf or a window holds.
        if selectedID == session.id {
            select(visibleIDs.compactMap { id in sessions.first { $0.id == id } }.last
                ?? sessions.last { !$0.isSumi && !$0.isMinimized && !$0.isDetached })
        } else {
            // The others re-flow into the space it left. A status-style refresh: the selection
            // didn't change, so keyboard focus stays where the user is (Sumi or ht may close it).
            onStatusChange?()
        }
        persist()
        notifier.updateBadge(count: attentionCount)
    }

    func select(_ session: TerminalSession?) {
        // Sumi has no tile; choosing it opens its panel.
        if let session, session.isSumi { onShowSumi?(); return }
        if let previous = selected { previous.lastViewedAt = Date() }
        // Choosing a minimized session is asking for it back.
        if let session, session.isMinimized {
            session.spec.minimized = nil
            persist()
        }
        selectedID = session?.id
        if let session {
            if session.unread { session.unread = false }
            if session.finishedUnseen { session.finishedUnseen = false }
            recent.removeAll { $0 == session.id }
            recent.insert(session.id, at: 0)
        }
        // A detached session is chosen by bringing its window forward. After the selection is
        // set: its window becoming key reports back as a choice of what is already chosen.
        if let session, session.isDetached { onShowDetached?(session) }
        onArrangementChange?()
        marksMayHaveChanged()
    }

    @discardableResult
    func rename(_ session: TerminalSession, to raw: String, source: LabelSource = .user) -> String? {
        let base = normalizeLabel(raw)
        guard !base.isEmpty else { return nil }
        // The user decides who is called what, also over a name another terminal had before.
        if source == .user { releaseFormerLabel(base, except: session.id) }
        let label = uniqueLabel(base, excluding: session.id)
        if label != session.label {
            var previous = session.spec.previousLabels ?? []
            previous.removeAll { $0 == label }
            previous.append(session.label)
            session.spec.previousLabels = Array(previous.suffix(8))
            session.spec.label = label
            session.syncNativeName()
            session.labelChanged()
            browsers(ownedBy: session).forEach { $0.ownerRenamed() }
        }
        session.spec.labelSource = source
        persist()
        onArrangementChange?()
        return label
    }

    func isReserved(_ label: String) -> Bool {
        reservedLabels = reservedLabels.filter { Date().timeIntervalSince($0.value) < 3600 }
        return reservedLabels[label] != nil || launchLabels.contains(label)
    }

    func confirm(_ title: String, _ message: String, completion: @escaping (Bool) -> Void) {
        guard let confirmHandler else { completion(false); return }
        confirmHandler(title, message, completion)
    }

    /// Hands naming back to the agent.
    func releaseLabel(_ session: TerminalSession) {
        session.spec.labelSource = .auto
        persist()
    }

    func sessionSurfaceReplaced(_ session: TerminalSession) {
        onSurfaceChange?(session)
        onArrangementChange?()
    }

    // MARK: - Lookup

    func find(_ target: String) -> TerminalSession? {
        if let uuid = UUID(uuidString: target) { return sessions.first { $0.id == uuid } }
        let label = normalizeLabel(target)
        // A single letter is short for its default name: "b" is @bravo.
        let spelled = label.count == 1 ? phoneticLabels.first { $0.hasPrefix(label) } : nil
        return sessions.first { $0.label == label }
            ?? sessions.first { ($0.spec.previousLabels ?? []).contains(label) }
            ?? spelled.flatMap { name in sessions.first { $0.label == name } }
    }

    func session(forEnvironmentID id: String?) -> TerminalSession? {
        guard let id, let uuid = UUID(uuidString: id) else { return nil }
        return sessions.first { $0.id == uuid }
    }

    // MARK: - Navigation

    func selectNextNeedingAttention() {
        let next = AttentionOrder.next(sessions.map(AttentionOrder.Item.init), after: selectedID)
        if let next, let session = sessions.first(where: { $0.id == next }) { select(session) }
    }

    /// Sidebar order: agents by project, then servers and shells.
    var navigationOrder: [TerminalSession] {
        projects.flatMap { $0.agents.flatMap { [$0] + chromeHelpers(ownedBy: $0) + browsers(ownedBy: $0) } } + utilities + looseBrowsers
    }

    func selectRelative(_ offset: Int) {
        let ordered = navigationOrder
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { $0.id == selectedID } ?? 0
        select(ordered[(index + offset + ordered.count) % ordered.count])
    }

    func select(index: Int) {
        let ordered = navigationOrder
        guard ordered.indices.contains(index) else { return }
        select(ordered[index])
    }

    // MARK: - Session callbacks

    func sessionStateChanged(_ session: TerminalSession, from previous: AgentState) {
        turnStateChanged(session)
        notifier.updateBadge(count: attentionCount)
        if previous == .working { markFinished(session) }
        onStatusChange?()
        chromeHelpers.stateChanged(session)
        // Sumi hears nothing of a Chrome helper: what it says comes from the user's signed-in pages.
        if !session.isChromeHelper { reportToSumi(session, from: previous) }
        healthStateChanged(session, from: previous)
        if !session.isChromeHelper { adoptIntoPhoneMode(session) }
        delegationStateChanged(session, from: previous)
        watchOverlaps(session, from: previous)
        agentToolsStateChanged(session)
        startupStateChanged(session)
        let isVisible = userIsLooking(at: session)
        switch session.state {
        case .needsInput(let reason):
            // Handed to Sumi: it hears instead, and the user only if it doesn't answer.
            if sumiTakesWait(session, reason: reason) { break }
            if !isVisible { session.unread = true }
            // A held request posts its own banner, with the request and its buttons.
            if session.hasHookApproval { break }
            notifier.post(session: session, title: "@\(session.label) needs you", body: reason, foreground: !isVisible, kind: .needsYou)
        case .idle where previous == .working && session.kind.isAgent && raceFinished(session):
            // Every agent on this task is done: one notification for the race, not one each.
            let all = [session] + raceSiblings(of: session)
            let changed = all.filter { ($0.diffStat?.files ?? 0) > 0 }.count
            notifier.post(session: session, title: "All \(all.count) agents finished",
                          body: "\(changed) changed files. Compare them side by side, then right-click the best → Pick This One.",
                          foreground: !NSApp.isActive, kind: .finished)
        case .idle where previous == .working && session.kind.isAgent:
            if !isVisible {
                session.unread = true
                notifier.post(session: session, title: "@\(session.label) finished", body: session.summary ?? "Turn complete", foreground: false, kind: .finished)
            }
        case .failed(let reason):
            if !isVisible { session.unread = true }
            // A box that stops takes all its agents with it: that is one notification, not ten.
            if session.stateSource == "cloud box" { break }
            notifier.post(session: session, title: "@\(session.label) failed", body: reason, foreground: !isVisible, kind: .failed)
        case .exited(let code) where session.kind == .server && code != 0:
            session.unread = true
            notifier.post(session: session, title: "@\(session.label) crashed", body: "exit \(code)", foreground: true, kind: .crashed)
        default:
            break
        }
    }

    /// The last agent of a race just finished.
    private func raceFinished(_ session: TerminalSession) -> Bool {
        let siblings = raceSiblings(of: session)
        return !siblings.isEmpty && siblings.allSatisfy { sibling in
            switch sibling.state {
            case .idle, .failed, .exited: return true
            default: return false
            }
        }
    }

    func sessionWantsAttention(_ session: TerminalSession, title: String, body: String) {
        guard !userIsLooking(at: session) else { return }
        session.unread = true
    }

    /// The user is looking at this session: on the canvas while the app is active, or in a
    /// detached window that is the key window.
    func userIsLooking(at session: TerminalSession) -> Bool {
        (visibleIDs.contains(session.id) && NSApp.isActive)
            || (session.isDetached && session.surface.window?.isKeyWindow == true)
    }

    /// Clicking into a tile's terminal makes it the selected session.
    func sessionFocused(_ session: TerminalSession) {
        if selectedID != session.id { select(session) }
        else if session.finishedUnseen { session.finishedUnseen = false; onStatusChange?() }
    }

    /// How long a finished agent stays marked as done before it reads as plain idle.
    static let finishedMarkDuration: TimeInterval = 180

    /// An agent's work is done: its turn ended and no background subagent is still running. It
    /// stays marked for a few minutes or until the user clicks into it, unless it is the only
    /// terminal on screen and they were already looking at it.
    func markFinished(_ session: TerminalSession) {
        guard session.kind.isAgent, session.state == .idle, session.runningSubagents.isEmpty,
              !(selectedID == session.id && NSApp.isActive && visibleIDs.count <= 1) else { return }
        session.finishedUnseen = true
        let finishedAt = session.stateChangedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.finishedMarkDuration) { [weak self, weak session] in
            // A later turn has its own mark and its own timer.
            guard let session, session.finishedUnseen, session.stateChangedAt == finishedAt else { return }
            session.finishedUnseen = false
            self?.onStatusChange?()
        }
    }

    // MARK: - Persistence

    private static let stateFileName = "sessions.json"
    var stateFile: URL { stateDirectory.appendingPathComponent(Self.stateFileName) }

    /// True when an earlier run left session state: an upgrade rather than a fresh install.
    static var hasSavedState: Bool {
        FileManager.default.fileExists(atPath: ControlPaths.supportDirectory.appendingPathComponent(stateFileName).path)
    }

    /// Writes run one at a time, so a quit's flush can't be overwritten by an older write.
    /// Every file the store writes goes through this one queue, so `flushPersist` waits for all of them.
    static let persistQueue = DispatchQueue(label: "dev.tako.persist", qos: .utility)

    /// Nothing is written until the last run's list was read (`loadSavedState`): a save before
    /// that would replace it with whatever this run has started so far.
    var mayPersist: Bool { persists && restoration.isLoaded && !restoration.savingHeld }

    func persist() {
        guard mayPersist else { return }
        persistWork?.cancel()
        let specs = savedSpecs, unreadable = restoration.unreadable
        let url = stateFile
        let work = DispatchWorkItem { Self.write(specs, unreadable: unreadable, to: url) }
        persistWork = work
        Self.persistQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Quitting: writes the sessions now instead of after persist's debounce, once any write
    /// already under way has landed.
    func flushPersist() {
        guard mayPersist else { return }
        persistWork?.cancel()
        persistWork = nil
        marksWork?.cancel()
        marksWork = nil
        // On screen until this moment.
        if NSApp.isActive { selected?.lastViewedAt = Date() }
        let specs = savedSpecs, unreadable = restoration.unreadable, marks = currentMarks()
        let url = stateFile, marksURL = marksFile
        Self.persistQueue.sync {
            Self.write(specs, unreadable: unreadable, to: url)
            marks.write(to: marksURL)
        }
        saveDesk(waiting: true)
        flushMessages()
    }

    /// Writes the sessions and what is queued for them; true once both are on disk.
    func persistNow() async -> Bool {
        guard mayPersist else { return !persists }
        persistWork?.cancel()
        persistWork = nil
        messagesChanged()
        let specs = savedSpecs, unreadable = restoration.unreadable, url = stateFile
        return await withCheckedContinuation { continuation in
            Self.persistQueue.async {
                let done: Void? = try? SavedListFile.encode(specs, unreadable: unreadable, pretty: true).write(to: url, options: .atomic)
                continuation.resume(returning: done != nil)
            }
        }
    }

    nonisolated private static func write(_ specs: [LaunchSpec], unreadable: [Data], to url: URL) {
        do {
            try SavedListFile.encode(specs, unreadable: unreadable, pretty: true).write(to: url, options: .atomic)
        } catch {
            EventLog.record("error", "couldn't save \(url.lastPathComponent): \(error)")
        }
    }

    /// Dev servers saved before they had an owner are given back to the agent whose workspace
    /// they serve; one whose agent is gone isn't restored, so its port is free again.
    static func ownedDevServers(_ specs: [LaunchSpec]) -> [LaunchSpec] {
        let agents = specs.filter(\.kind.isAgent)
        let ids = Set(agents.map(\.id))
        return specs.compactMap { spec in
            guard spec.kind == .server else { return spec }
            if let owner = spec.owner { return ids.contains(owner) ? spec : nil }
            guard spec.labelSource == .auto, spec.label.hasSuffix("-dev"),
                  let agent = agents.first(where: { $0.isWorktree && $0.workPath == expandTilde(spec.cwd) && $0.port == spec.port })
            else { return spec }
            var adopted = spec
            adopted.owner = agent.id
            return adopted
        }
    }

    // MARK: - Labels

    private func defaultLabel(for spec: LaunchSpec) -> String {
        let folder = URL(fileURLWithPath: expandTilde(spec.cwd)).lastPathComponent
        switch spec.kind {
        case .server: return normalizeLabel(folder + "-server")
        case .shell: return normalizeLabel(folder)
        default: return normalizeLabel(folder)
        }
    }

    /// The first free name in alpha…zulu; after all 26, alpha-2 and so on.
    func nextPhoneticLabel(excluding id: UUID? = nil) -> String {
        let taken = labelsInUse(excluding: id)
            .union(launchLabels.occupied(excluding: id ?? UUID()))
        if let free = phoneticLabels.first(where: { !taken.contains($0) }) { return free }
        return SessionLabelReservations.available(phoneticLabels[0], taken: taken)
    }

    /// Labels are addresses, so they must be unique: api, api-2, api-3.
    private func uniqueLabel(_ base: String, excluding id: UUID, formerToo: Bool = true) -> String {
        let taken = labelsInUse(excluding: id, formerToo: formerToo).union(launchLabels.occupied(excluding: id))
        return SessionLabelReservations.available(base, taken: taken)
    }
}

/// Pending sessions use the same address space as sessions already on screen.
struct SessionLabelReservations {
    private var labels: [UUID: String] = [:]

    mutating func reserve(_ base: String, for id: UUID, occupied: Set<String>) -> String {
        let label = Self.available(base, taken: occupied.union(self.occupied(excluding: id)))
        labels[id] = label
        return label
    }

    mutating func release(_ id: UUID) { labels[id] = nil }

    func label(for id: UUID) -> String? { labels[id] }

    func contains(_ label: String) -> Bool { labels.values.contains(label) }

    func occupied(excluding id: UUID) -> Set<String> {
        Set(labels.filter { $0.key != id }.map(\.value))
    }

    static func available(_ base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var counter = 2
        while taken.contains("\(base)-\(counter)") { counter += 1 }
        return "\(base)-\(counter)"
    }
}

struct PreparedSessionLaunch {
    var spec: LaunchSpec
    let config: ProjectConfig?
    let error: UserFacingError?
    /// Why the agent has no worktree though one was asked for.
    var isolationFailure: String? = nil
    /// The account its project's agents use, when the user set one.
    var projectAccount: String? = nil
}

/// Git worktree operations must be serialized, and none of this preparation touches UI state.
enum SessionLaunchPreparation {
    private static let queue = DispatchQueue(label: "dev.tako.session.prepare", qos: .userInitiated)

    static func prepare(_ spec: LaunchSpec, resume: Bool = false, worktree: Bool = false,
                        isolateIfPossible: Bool = false) async -> PreparedSessionLaunch {
        guard spec.kind.isAgent else { return PreparedSessionLaunch(spec: spec, config: nil, error: nil) }
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: resolve(spec, resume: resume, worktree: worktree,
                                                       isolateIfPossible: isolateIfPossible))
            }
        }
    }

    /// `prepare` for tests of what it settles. Blocks on Git, so the app never calls it.
    static func synchronous(_ spec: LaunchSpec, resume: Bool, worktree: Bool) -> PreparedSessionLaunch {
        guard spec.kind.isAgent else { return PreparedSessionLaunch(spec: spec, config: nil, error: nil) }
        return queue.sync { resolve(spec, resume: resume, worktree: worktree, isolateIfPossible: false) }
    }

    static func configuration(for path: String, fallback: ProjectConfig?) async -> ProjectConfig? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: loadConfig(path) ?? fallback) }
        }
    }

    /// Reads a project's settings, which takes Git. Replaced in tests, which check the thread.
    nonisolated(unsafe) static var loadConfig: (String) -> ProjectConfig? = { ProjectConfig.load(for: $0) }

    private static func resolve(_ original: LaunchSpec, resume: Bool, worktree: Bool,
                                isolateIfPossible: Bool) -> PreparedSessionLaunch {
        var spec = original
        var errorMessage: UserFacingError?
        var isolationFailure: String?
        // Cloud or this Mac is settled here, once, and saved: restoring and reattaching follow it
        // even when the project's setting changes later. Before the worktree, since a cloud
        // agent's is made on its box and never on this Mac.
        if !resume, spec.cloud == nil, spec.sumi != true, CloudSettings.anyCloud {
            spec.cloud = CloudSettings.isCloud(folder: spec.cwd)
        }
        if !resume, worktree || isolateIfPossible {
            switch spec.isCloud ? CloudTransport.workspace(for: spec) : Workspaces.prepare(spec: spec) {
            case .success(let prepared):
                spec = prepared
            case .failure(let error):
                // Automatic isolation is optional outside repositories. Explicit requests
                // retain the existing fallback explanation, as do actual Git setup failures.
                let optionalNonRepository: Bool
                if case .notARepo = error { optionalNonRepository = isolateIfPossible && !worktree }
                else { optionalNonRepository = false }
                isolationFailure = error.description
                if !optionalNonRepository {
                    errorMessage = UserFacingError(headline: "Worktree not created.",
                                                   detail: "\(error.description.capitalizedFirst). Started in \(abbreviateHome(spec.cwd)) instead.")
                }
            }
        }
        let config = !resume || spec.port == nil ? loadConfig(expandTilde(spec.cwd)) : nil
        let account = !resume && spec.account == nil ? ProjectAccounts.account(folder: original.cwd, kind: spec.kind) : nil
        return PreparedSessionLaunch(spec: spec, config: config, error: errorMessage, isolationFailure: isolationFailure, projectAccount: account)
    }
}

/// The parts of a session that views observing the store (not the session) depend on.
@MainActor
private struct SessionOutline: Equatable {
    let id: UUID
    let label: String
    let state: AgentState
    let stateChangedAt: Date
    let summary: String?
    let cwd: String
    let git: GitInfo?
    let pinnedToGrid: Bool
    let minimized: Bool
    let readyForReview: Bool
    let port: Int?

    init(_ session: TerminalSession) {
        id = session.id
        label = session.label
        state = session.state
        stateChangedAt = session.stateChangedAt
        summary = session.summary
        cwd = session.spec.cwd
        git = session.git
        pinnedToGrid = session.pinnedToGrid
        minimized = session.isMinimized
        readyForReview = session.readyForReview
        port = session.spec.port
    }
}
