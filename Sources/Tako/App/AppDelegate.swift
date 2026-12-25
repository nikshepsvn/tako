import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let store = SessionStore()
    private var windowController: MainWindowController?
    private var controlServer: ControlServer?
    private var hookServer: HookServer?
    private let inspector = ProcessInspector.shared
    private let gitInspector = GitInspector()
    private var statusBar: StatusBarController?
    private var diffPace = DiffPace()
    private var lastBrowserTidy = Date()
    /// When the steward last measured; it runs on the poll, but at most once a minute.
    private var lastStewardUpdate: Date?
    private var lastRegistryStatus: [UUID: String] = [:]
    private var diffStatsInFlight = false
    private var gitInFlight = false
    private var quickAskHotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // As a unit-test host, don't spawn terminals or take over the live control socket.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        if handOffToRunningInstance() { return }
        guard GhosttyRuntime.shared.start() else {
            let alert = NSAlert()
            alert.messageText = "Tako couldn't start the terminal engine"
            alert.informativeText = "libghostty failed to initialize. Check Console for messages from tako."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        CloudAvailability.shared.watchConnection()
        Theme.load(from: GhosttyRuntime.shared.config)
        AppSettings.settleAutoSleepDefault(existingInstall: SessionStore.hasSavedState)
        FirstRun.settle(existingInstall: SessionStore.hasSavedState)
        // Marks each run in events.jsonl, so `ht doctor` can count sweeps per launch.
        EventLog.record("launch", "Tako started", fields: ["pid": Int(getpid())])
        // Read before anything can start a session or save the list; see SessionStore+Restore.
        store.loadSavedState()
        sweepLastRun()
        TerminalSessionFactory.store = store
        startHookServer()
        AgentIntegration.install()
        Task { await ChannelsMigration.runIfNeeded() }
        NSApp.mainMenu = MainMenu.build(target: self)

        let controller = MainWindowController(store: store)
        windowController = controller
        controller.showWindow(nil)
        LaunchTiming.watchWindow(controller.window)
        whenDrawn(controller.window) { [weak self] in
            self?.windowDrawn = true
            self?.restoreWhenReady()
        }

        statusBar = StatusBarController(store: store)
        startControlServer()
        Steward.shared.start(store: store)
        Steward.shared.onEscalation = { [weak store] in store?.reportToSumi($0) }
        Steward.shared.onSleepCandidate = { [weak store] in
            guard AppSettings.autoSleepEnabled, let store else { return false }
            store.sleep($0)
            return $0.isAsleep
        }
        startInspector()
        store.onAgentStarting = { [weak self] in self?.startupWatch.begin() }
        store.onQuit = { [weak self] in
            self?.quitConfirmed = true
            NSApp.terminate(nil)
        }
        store.notifier.onActivate = { [weak self] id in
            guard let self, let session = self.store.sessions.first(where: { $0.id == id }) else { return }
            self.windowController?.showWindow(nil)
            self.store.select(session)
        }
        store.notifier.onApprovalAction = { [weak self] id, answer in
            guard let self, let session = self.store.sessions.first(where: { $0.id == id }) else { return }
            _ = self.store.answer(session, answer)
        }
        // In view means on the canvas of the key window; a banner would repeat what they see.
        store.notifier.isLooking = { [weak store] session in
            NSApp.keyWindow != nil && store?.userIsLooking(at: session) == true
        }
        store.notifier.requestAuthorization()
        updateQuickAskHotKey()
        NotificationCenter.default.addObserver(forName: .quickAskSettingChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateQuickAskHotKey() }
        }

        store.loadUsage()
        store.notifier.onLinkActivate = { [weak store] in store?.onShowSumi?() }
        store.notifier.onCloudLimitRaised = { CloudSessions.active?.limitChanged() }
        // Off by default: nothing listens or browses until the user turns Link on.
        store.startLink()
        NSApp.activate(ignoringOtherApps: true)
        LaunchTiming.mark(.didFinish)
    }

    private var windowDrawn = false
    /// What the last run started and the sweep couldn't stop; nil until the sweep is done.
    private var oldCopies: OldCopies?
    private var restoring = false

    /// Stops what the last run left. A Tako that is still quitting gets a moment to finish; one
    /// that stays keeps its agents, so the user decides and nothing is restored beside them.
    private func sweepLastRun(again ledger: ProcessLedger? = nil) {
        SessionReaper.sweepLeftovers(again: ledger) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .done(let copies):
                self.oldCopies = copies
                self.restoreWhenReady()
            case .ownerRunning(let ledger):
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "The last Tako is still running"
                alert.informativeText = "Its agents are still at work, so yours stay closed: two copies would write to the same conversations. Quit it (process \(ledger.ownerPID)), then try again."
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Quit")
                if alert.runModal() == .alertFirstButtonReturn { self.sweepLastRun(again: ledger) } else { NSApp.terminate(nil) }
            }
        }
    }

    /// Restores once the window is on screen and the sweep has stopped what the last run left, so
    /// a resumed agent or server never overlaps its old copy (same conversation, same worktree
    /// lock, same port). Then collects what closed sessions left behind.
    private func restoreWhenReady() {
        guard windowDrawn, let oldCopies, !restoring else { return }
        restoring = true
        let store = self.store
        Task { @MainActor in
            await store.restoreSessions(oldCopies: oldCopies)
            store.rearmContinues()
            // Once restoring has settled: it runs the CLI once per account.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { store.watchSignIns() }
            LaunchTiming.watchRestore(store.sessions)
            // Git over every repository: not while the agents are coming up.
            try? await Task.sleep(for: .seconds(10))
            store.collectLeftoverWork()
        }
    }

    /// Runs `body` once `window`'s first contents are on screen: before the run loop sleeps, and
    /// after Core Animation's observer (order 2,000,000) and LaunchTiming's. A window that never
    /// shows (Tako launched hidden, or behind a full-screen app) isn't waited for past a second.
    private func whenDrawn(_ window: NSWindow?, _ body: @escaping @MainActor () -> Void) {
        let giveUp = Date().addingTimeInterval(1)
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_002) { observer, _ in
            MainActor.assumeIsolated {
                guard window?.occlusionState.contains(.visible) == true || Date() >= giveUp else { return }
                CFRunLoopObserverInvalidate(observer)
                body()
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // Wakes the loop, so the observer looks again even when nothing else happens.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {}
    }

    /// Codex and agy report nothing when they come up: their screens are watched closely while
    /// they start, instead of once per poll.
    private lazy var startupWatch = StartupWatch(
        sessions: { [weak store] in store?.sessions ?? [] },
        processes: { [inspector] reply in inspector.look { snapshots in DispatchQueue.main.async { MainActor.assumeIsolated { reply(snapshots) } } } },
        found: { [weak self] in self?.trackAgentProcess($0, $1) })

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        confirmQuit() ? .terminateNow : .terminateCancel
    }

    private var quitConfirmed = false
    private var closingBrowsersToQuit = false

    /// Asked once per quit, before anything shuts down.
    private func confirmQuit() -> Bool {
        guard windowController != nil, !quitConfirmed else { return true }
        let busy = store.sessions.filter { $0.state == .working || $0.state.needsAttention }
        if !busy.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Quit Tako?"
            alert.informativeText = "\(busy.map { "@" + $0.label }.joined(separator: ", ")) \(busy.count == 1 ? "is" : "are") still working. Agent conversations resume the next time you open Tako."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { quitConfirmed = false; return false }
        }
        quitConfirmed = true
        return true
    }

    /// Quit while Chromium runs. CefSwift's own handler waits for every page to close itself,
    /// which can stall the quit forever; instead close the browsers outright and quit a moment
    /// later. Returns true when the quit may go ahead now.
    func terminateWithBrowsers() -> Bool {
        if closingBrowsersToQuit { return true }
        guard confirmQuit() else { return false }
        closingBrowsersToQuit = true
        for session in store.sessions where session.kind == .browser { session.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard windowController != nil else { return }
        // Written now, not after persist's debounce: the process ends when this returns.
        store.flushPersist()
        controlServer?.stop()
        hookServer?.stop()
        // Agents, shells and servers stop with Tako; agents resume at the next launch. A
        // detached terminal is only a window of its own, so it stops too.
        // Plus terminals never traced to a session: their shells ran only programs that hide
        // their environment, so their jobs are recorded under the terminal instead.
        let unclaimed = ProcessInspector.unclaimedPrefix
        let sessions = store.sessions.filter { $0.kind != .browser }.map(\.id.uuidString) + [unclaimed]
        let inspector = self.inspector
        SessionReaper.stopAllForQuit(sessions: sessions) { id, done in
            if id == unclaimed { inspector.takeUnclaimedProcesses(completion: done) } else { inspector.takeProcesses(ofSession: id, completion: done) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController?.showWindow(nil)
        return true
    }

    /// One Tako owns the socket and the session list. A second copy (another build, a
    /// double launch) activates the first and quits instead of stealing them. One that holds the
    /// socket without answering is asked about: taking the socket would cut its agents off.
    private func handOffToRunningInstance() -> Bool {
        while true {
            switch RunningInstance.probe() {
            case .none: return false
            case .answering: break
            case .silent:
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Another Tako isn't responding"
                alert.informativeText = "It's open but didn't answer, and it may still be running your agents. Wait a moment and try again, or quit it in Activity Monitor first."
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Quit")
                if alert.runModal() == .alertFirstButtonReturn { continue }
                NSApp.terminate(nil)
                return true
            }
            break
        }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != getpid() }
        others.first?.activate()
        NSApp.terminate(nil)
        return true
    }

    private func startControlServer() {
        let store = self.store
        let inspector = self.inspector
        let server = ControlServer(path: ControlPaths.socketPath, identify: { inspector.identify(pid: $0) }, advisor: { sessionID, payload in
            store.adviseEditHook(sessionID: sessionID, payload: payload)
        }) { request, caller, peer, reply in
            if request.cmd == .heavy { Steward.shared.handleHeavy(request, caller: caller, peer: peer, reply: reply); return }
            ChromeHelperGate(store: store, caller: caller).pass(request, reply: reply) {
                ControlHandler(store: store, caller: caller).handle($0, reply: $1)
            }
        }
        do {
            try server.start()
            controlServer = server
            LaunchTiming.socketListening()
        } catch {
            NSLog("tako: control socket failed: %@", String(describing: error))
        }
    }

    private func startHookServer() {
        let store = self.store
        // The same listener is the bridge agents on cloud boxes reach Tako through (Bridge.swift).
        let bridge = BridgeRouter(store: store)
        let server = HookServer(advisor: { sessionID, body in
            store.adviseEditHook(sessionID: sessionID, payload: body)
        }, router: { bridge.route($0, session: $1, connection: $2) }) { source, sessionID, body, sentAt in
            store.receiveHook(source: source, sessionID: sessionID, payload: body, sentAt: sentAt)
        }
        do {
            try server.start()
            hookServer = server
            AgentIntegration.hookPort = server.port
            Bridge.port = server.port
        } catch {
            NSLog("tako: hook listener failed: %@", String(describing: error))
        }
    }

    private func startInspector() {
        inspector.start { [weak self] snapshots in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.apply(snapshots) }
            }
        }
        inspectorPace = InspectorPace(inspector: inspector, store: store)
    }

    private var inspectorPace: InspectorPace?
    /// Focus and layout changes, thermal state and memory pressure still rebalance at once.
    private static let stewardInterval: TimeInterval = 60

    private func apply(_ snapshots: [String: ProcessSnapshot]) {
        if lastStewardUpdate.map({ Date().timeIntervalSince($0) >= Self.stewardInterval }) ?? true {
            lastStewardUpdate = Date()
            Steward.shared.update(snapshots)
        } else {
            Steward.shared.refreshTrees(snapshots)
            if Steward.shared.queuedLaunches > 0 { Steward.shared.drainLaunches() }
        }
        refreshGit()
        refreshDiffStats()
        if Date().timeIntervalSince(lastBrowserTidy) > 120 {
            lastBrowserTidy = Date()
            store.tidyBrowsers()
        }
        CloudBrowsers.shared.endSignIns()
        store.settleSwarms()
        CloudSessions.tickIfNeeded(store.sessions, coming: Array(store.restoration.waiting.keys),
                                   settled: oldCopies != nil && !store.restoration.isUnderWay)
        for session in store.sessions {
            correctStaleWorking(session)
            // Before the queue, so a message is never typed into the trust prompt.
            session.checkTrustPrompt()
            session.retryPendingMessages()
            if session.kind.isAgent { trackAgentProcess(session, snapshots[session.id.uuidString]) }
            guard let snapshot = snapshots[session.id.uuidString] else { continue }
            // A cloud agent's ports are its box's (CloudPorts); its processes here have none.
            if session.spec.cloud != true, session.ports != snapshot.ports { session.ports = snapshot.ports }
            session.portsSeen.looked(at: snapshot.takenAt)
            if session.foregroundProcess != snapshot.foreground { session.foregroundProcess = snapshot.foreground }
            session.backgroundShells = snapshot.backgroundShells
            session.nestedShells = snapshot.nestedShells
            session.agentCLI = session.kind.isAgent ? nil : snapshot.agentCLIs.sorted().first
            if session.kind == .claude {
                if let status = snapshot.claudeStatus {
                    lastRegistryStatus[session.id] = status
                    // A "busy" older than the last hook (the Stop that ended the turn) is stale.
                    if status != "busy" || !registryBusyIsStale(writtenAt: snapshot.claudeStatusAt, lastHookAt: session.lastHookAt) {
                        session.apply(.registryStatus(status), source: "claude registry")
                    }
                }
            }
            if session.kind == .server, case .exited = session.state, snapshot.foreground != nil {
                session.apply(.processStarted, source: "process", force: .running)
            }
            if !session.kind.isAgent, session.state == .starting { session.apply(.processStarted, source: "process") }
        }
        inspectorPace?.refresh()
    }

    /// Claude fires no Stop hook when the user interrupts with Esc; the registry's "idle" then
    /// settles it once hooks have been quiet for a while.
    private func correctStaleWorking(_ session: TerminalSession) {
        guard session.kind == .claude, session.state == .working,
              Date().timeIntervalSince(session.lastHookAt) > 12,
              Date().timeIntervalSince(session.stateChangedAt) > 12 else { return }
        if lastRegistryStatus[session.id] == "idle" { session.apply(.processStarted, source: "claude registry", force: .idle) }
    }

    private func refreshDiffStats() {
        // In this order: a turn that can't be taken now stays due.
        guard !diffStatsInFlight, let turn = diffPace.next(at: ProcessInfo.processInfo.systemUptime) else { return }
        let all = turn == .everyAgent
        let agents = store.sessions.filter { session in
            session.kind.isAgent && !session.spec.isCloud && (all || session.state == .working || session.id == store.selectedID)
        }
        guard !agents.isEmpty else { return }
        diffStatsInFlight = true
        let jobs = agents.map { ($0.id, WorkspaceStats.Target($0.spec)) }
        let targets = Set(jobs.map { $0.1 })
        DispatchQueue.global(qos: .utility).async {
            // Runs no git for a workspace where nothing changed.
            let readings = Dictionary(uniqueKeysWithValues: targets.map { ($0, WorkspaceStats.shared.reading($0)) })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.diffStatsInFlight = false
                    for (id, target) in jobs {
                        guard let session = self.store.sessions.first(where: { $0.id == id }), WorkspaceStats.Target(session.spec) == target,
                              let reading = readings[target] else { continue }
                        if session.diffStat != reading.diff { session.diffStat = reading.diff }
                        // Git failing says nothing about the work: a warning already up stays up.
                        guard target.isWorktree, reading.risk != nil || !reading.folderExists else { continue }
                        let risk = reading.risk.flatMap { $0.isEmpty ? nil : $0 }
                        if session.atRisk != risk { session.atRisk = risk }
                    }
                }
            }
        }
    }

    private func refreshGit() {
        guard !gitInFlight, !store.sessions.isEmpty else { return }
        gitInFlight = true
        // A cloud agent's repository is on its box: this Mac's is read once, to group it by project.
        let dirs = Dictionary(uniqueKeysWithValues: store.sessions.filter { !$0.spec.isCloud || $0.git == nil }
            .map { ($0.id, $0.spec.isCloud ? expandTilde($0.spec.cwd) : $0.spec.workPath) })
        let uniqueDirs = Set(dirs.values)
        let git = gitInspector
        DispatchQueue.global(qos: .utility).async {
            let infos = Dictionary(uniqueKeysWithValues: uniqueDirs.map { ($0, git.info(for: $0)) })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.gitInFlight = false
                    for session in self.store.sessions {
                        guard let dir = dirs[session.id], session.spec.isCloud || dir == session.spec.workPath else { continue }
                        let info = (infos[dir] ?? nil).map { session.spec.isCloud ? $0.onBox(session.spec) : $0 }
                        if session.git != info { session.git = info }
                    }
                }
            }
        }
    }

    /// Agents run inside a shell, so "the agent quit" shows up as its process disappearing while
    /// the shell stays. Hooks report this for Claude; this covers Codex and crashes.
    private func trackAgentProcess(_ session: TerminalSession, _ snapshot: ProcessSnapshot?) {
        guard let adapter = session.kind.adapter else { return }
        // Cloud seam: the CLI runs on the box; its tmux session there (polled) stands in for it.
        let cloud = CloudSessions.active?.isCloud(session.id) == true
        let alive = (snapshot?.agentCLIs.contains(adapter.command) ?? false) || (cloud && CloudSessions.active?.remoteAlive(session.id) == true)
        if session.isAsleep {
            if alive, let since = session.fellAsleepAt, Date().timeIntervalSince(since) > 8 { session.abortSleep() }
            if !alive { session.cliExitSeen() }
            return
        }
        // Woken while its CLI was still quitting: the resume waits for it to go.
        if session.resumeAwaitsExit {
            if !alive {
                session.cliExitSeen()
            } else if let since = session.fellAsleepAt, Date().timeIntervalSince(since) > 8 {
                session.cliStayedRunning()
            }
            return
        }
        if alive {
            session.agentProcessSeen = true
            if case .exited = session.state { session.apply(.processStarted, source: "process", force: .idle) }
            // Codex reports nothing until its first turn ends: once it's running, it's at rest,
            // or already at work on the task it was started with.
            // Its app-server runs before the TUI draws, so a live process alone isn't ready: wait
            // for the prompt, with no menu (trust, update, sign-in) over it.
            if !adapter.reportsStart || cloud, session.state == .starting, session.showsAgentPrompt {
                session.apply(.processStarted, source: "process", force: session.stateOnceUp)
            }
        } else if session.agentProcessSeen || Date().timeIntervalSince(session.createdAt) > 20 {
            if case .exited = session.state { return }
            session.agentProcessSeen = false
            session.apply(.childExited(0), source: "process")
        }
    }

    // MARK: - Menu actions

    @objc func newSessionOfKind(_ sender: Any?) {
        guard let kind = (sender as? KindSender)?.kind else { return }
        if kind == .server { windowController?.presentNewSession(kind: .server) } else { windowController?.quickCreate(kind) }
    }

    @objc func showAbout(_ sender: Any?) {
        let build = BuildInfo.current
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: build.version, .version: build.detail])
    }

    /// The agents the last quit cut off mid-turn; the sidebar offers the same.
    @objc func continueInterrupted(_ sender: Any?) {
        guard !store.interruptedSessions.isEmpty else { NSSound.beep(); return }
        store.continueInterrupted()
    }

    @objc func find(_ sender: Any?) { windowController?.showSearch() }
    @objc func findNext(_ sender: Any?) { store.selected?.surface.performBinding("navigate_search:next") }
    @objc func findPrevious(_ sender: Any?) { store.selected?.surface.performBinding("navigate_search:previous") }
    @objc func openPreview(_ sender: Any?) {
        if let port = (sender as? PortSender)?.port ?? store.selected?.ports.first { return PreviewWindowController.show(port: port) }
        guard let there = store.selected?.boxPorts.first else { NSSound.beep(); return }
        Task { @MainActor in
            guard let server = await there.open() else { return NSSound.beep() }
            PreviewWindowController.show(port: server.port)
        }
    }
    /// Channels only load servers from Claude's own MCP config, so turning this on registers
    /// Tako there with `claude mcp add --scope user` (and off removes it), after asking.
    @objc func toggleChannels(_ sender: NSMenuItem) {
        let enabling = !SessionStore.channelsEnabled
        let alert = NSAlert()
        alert.messageText = enabling ? "Deliver messages via Claude channels?" : "Stop using Claude channels?"
        alert.informativeText = enabling
            ? "Messages from other agents arrive in Claude as channel events instead of typed text. This registers Tako in your Claude config (claude mcp add --scope user tako), and Claude asks you to confirm the development channel when each session starts. Applies to new or restarted sessions."
            : "Removes Tako from your Claude config (claude mcp remove --scope user tako). Messages go back to being typed in."
        alert.addButton(withTitle: enabling ? "Turn On" : "Turn Off")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let command = enabling
            ? "claude mcp add --scope user tako \(shellQuote(AgentIntegration.htPath)) mcp"
            : "claude mcp remove --scope user tako"
        Task { @MainActor in
            let output = await Task.detached(priority: .userInitiated) {
                runProcess("/bin/zsh", ["-lic", command], timeout: 30)
            }.value
            if output == nil && enabling {
                let failure = NSAlert()
                failure.messageText = "Couldn't register Tako with Claude"
                failure.informativeText = "Running `\(command)` failed. Check that `claude` is on your PATH."
                failure.runModal()
                return
            }
            SessionStore.channelsEnabled = enabling
            // Registered under the new name already; nothing for the launch migration to redo.
            if enabling { UserDefaults.standard.set(true, forKey: ChannelsMigration.doneKey) }
            sender.state = enabling ? .on : .off
        }
    }
    @objc func cleanUpWorktrees(_ sender: Any?) { windowController?.presentWorktreeCleanup() }
    @objc func showCloudBoxes(_ sender: Any?) { windowController?.presentCloudBoxes() }
    @objc func toggleInspectorPane(_ sender: Any?) { windowController?.toggleInspector() }
    @objc func toggleSidebarPane(_ sender: Any?) { windowController?.toggleSidebar() }
    @objc func toggleSumi(_ sender: Any?) { windowController?.toggleSumi() }
    @objc func newBrowser(_ sender: Any?) { store.openBrowser() }
    @objc func minimizeTile(_ sender: Any?) {
        guard let session = store.selected else { NSSound.beep(); return }
        store.setMinimized(session, !session.isMinimized)
    }
    /// Agents use Tako's browsers by default; this also lets Claude agents use the
    /// user's own Chrome (Claude in Chrome). Applies to agents started afterwards.
    @objc func toggleOutsideChrome(_ sender: NSMenuItem) {
        AgentBrowser.agentsMayUseOutsideChrome.toggle()
        sender.state = AgentBrowser.agentsMayUseOutsideChrome ? .on : .off
        AgentIntegration.install()
    }
    /// View › Theme: applies to the window at once, and to every launch after.
    @objc func chooseWindowTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let theme = WindowTheme(rawValue: raw) else { return }
        Theme.setWindow(theme)
        sender.menu?.items.forEach { $0.state = $0 === sender ? .on : .off }
    }
    @objc func reviewSelected(_ sender: Any?) {
        if let session = store.selected { windowController?.showInspector(for: session) }
    }
    @objc func showSwitcher(_ sender: Any?) { windowController?.toggleSwitcher() }
    @objc func showStandup(_ sender: Any?) { windowController?.toggleStandup() }
    @objc func layoutFocus(_ sender: Any?) { store.setLayout(.focus) }
    @objc func layoutSplit(_ sender: Any?) { store.setLayout(.split) }
    @objc func layoutGrid(_ sender: Any?) { store.setLayout(.grid) }
    @objc func toggleZoom(_ sender: Any?) { store.toggleZoom(store.selectedID) }
    @objc func evenOutTiles(_ sender: Any?) { windowController?.evenOutTiles() }
    /// View › Move Tile: the menu item's tag is the edge's index in `LayoutEdge.allCases`.
    @objc func moveTile(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, LayoutEdge.allCases.indices.contains(tag) else { return }
        windowController?.moveFocusedTile(to: LayoutEdge.allCases[tag])
    }
    @objc func quickAsk(_ sender: Any?) { windowController?.toggleQuickAsk() }

    private func updateQuickAskHotKey() {
        guard AppSettings.quickAskEnabled else { quickAskHotKey = nil; return }
        guard quickAskHotKey == nil else { return }
        quickAskHotKey = GlobalHotKey(keyCode: GlobalHotKey.quickAsk.keyCode, modifiers: GlobalHotKey.quickAsk.modifiers) { [weak self] in
            self?.windowController?.toggleQuickAsk()
        }
    }
    @objc func forkSelected(_ sender: Any?) {
        // Forking needs a conversation: nothing to fork before the first prompt.
        if let session = store.selected, store.fork(session) { return }
        NSSound.beep()
    }
    @objc func openInEditor(_ sender: Any?) {
        if let session = store.selected { Editors.open(session.spec.workPath) }
    }

    @objc func newSession(_ sender: Any?) { windowController?.presentNewSession() }
    @objc func newCloudSession(_ sender: Any?) { windowController?.presentNewCloudSession() }
    @objc func newShellHere(_ sender: Any?) { windowController?.quickCreate(.shell) }
    @objc func newClaudeHere(_ sender: Any?) { windowController?.quickCreate(.claude) }
    @objc func newCodexHere(_ sender: Any?) { windowController?.quickCreate(.codex) }
    @objc func newAgyHere(_ sender: Any?) { windowController?.quickCreate(.agy) }

    @objc func closeSession(_ sender: Any?) {
        // ⌘W in Settings, a preview or any other window closes that window, not a terminal. A
        // sheet or panel on a terminal window counts as that window.
        if let key = NSApp.keyWindow {
            var owner = key
            while let parent = owner.sheetParent ?? owner.parent { owner = parent }
            if windowController?.isTerminalWindow(owner) != true {
                // Borderless panels (Quick Ask) have no close button for performClose to press.
                if key.styleMask.contains(.closable) { key.performClose(sender) } else { key.close() }
                return
            }
        }
        if let session = store.selected { windowController?.confirmClose(session) }
    }

    @objc func restartSession(_ sender: Any?) {
        if let session = store.selected { windowController?.confirmRestart(session) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let outbound = item.action == #selector(moveSelectedToCloud(_:))
        guard outbound || item.action == #selector(moveSelectedToMac(_:)) else { return true }
        guard let session = store.selected else { return false }
        return SessionStore.canOfferMove(session, toCloud: outbound, connected: CloudAvailability.shared.canMove)
    }

    @objc func moveSelectedToCloud(_ sender: Any?) {
        if let session = store.selected { store.requestCloudMove(session, toCloud: true) }
    }

    @objc func moveSelectedToMac(_ sender: Any?) {
        if let session = store.selected { store.requestCloudMove(session, toCloud: false) }
    }

    @objc func renameSession(_ sender: Any?) {
        if let session = store.selected { windowController?.presentRename(session) }
    }

    @objc func nextWaiting(_ sender: Any?) { store.selectNextNeedingAttention() }
    @objc func allowNext(_ sender: Any?) { answerNext(.approve) }
    @objc func denyNext(_ sender: Any?) { answerNext(.deny) }

    /// The focused agent if it's waiting, otherwise the one that has waited longest.
    private func answerNext(_ answer: PromptAnswer) {
        // A key held down is one press, however often it repeats.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        guard let target = store.answerTarget else { NSSound.beep(); return }
        switch store.pressAnswer(target, answer) {
        case .success(.answered): break
        case .success(.readFirst):
            // The request is open on its card now, so the card has to be in sight.
            store.select(target)
            windowController?.showSidebar()
        case .failure:
            NSSound.beep()
            store.select(target)
        }
    }
    @objc func nextSession(_ sender: Any?) { store.selectRelative(1) }
    @objc func previousSession(_ sender: Any?) { store.selectRelative(-1) }

    @objc func selectSessionByIndex(_ sender: NSMenuItem) { store.select(index: sender.tag) }

    @objc func installCLI(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Use ht from any terminal"
        alert.informativeText = "Add this line to your ~/.zshrc:\n\nexport PATH=\"$HOME/.tako/bin:$PATH\"\n\nThen run `ht ls` to list terminals or `ht send @api \"…\"` to message one. The claude, codex and agy wrappers in that folder add Tako's hooks automatically."
        alert.addButton(withTitle: "Copy Line")
        alert.addButton(withTitle: "Done")
        // On the window it was asked from (Settings › Integrations, or the main window).
        presentAlert(alert, in: nil) { response in
            guard response == .alertFirstButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("export PATH=\"$HOME/.tako/bin:$PATH\"", forType: .string)
        }
    }
}
