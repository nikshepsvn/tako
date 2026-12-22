import AppKit
import Network
import SwiftUI
import XCTest
@testable import Tako

/// Opt-in native visual QA. Fixtures never launch a PTY, restore sessions, or persist state.
/// Run with TEST_RUNNER_TAKO_CAPTURE_UI=/absolute/output/directory in xcodebuild's environment.
@MainActor
final class InterfaceSnapshotTests: XCTestCase {
    func testCaptureInterface() throws {
        guard let path = ProcessInfo.processInfo.environment["TAKO_CAPTURE_UI"], !path.isEmpty else {
            throw XCTSkip("Set TAKO_CAPTURE_UI to capture native interface previews.")
        }
        guard GhosttyRuntime.shared.app == nil else {
            throw XCTSkip("Visual fixtures require an inactive Ghostty runtime.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let sessions = fixtures()
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        v2State(store, sessions: sessions)
        store.inspectorTab = .info
        let actions = inertActions

        try capture(SidebarView(store: store, actions: actions), size: NSSize(width: 336, height: 900),
                    name: "sidebar", output: output)
        try capture(InspectorView(store: store, actions: actions), size: NSSize(width: 360, height: 900),
                    name: "inspector-info", output: output)
        store.inspectorTab = .activity
        try capture(InspectorView(store: store, actions: actions), size: NSSize(width: 360, height: 740),
                    name: "inspector-activity", output: output)
        store.inspectorTab = .info
        try capture(QuickSwitcherView(store: store, quickCreate: { _ in }, dismiss: {}),
                    size: NSSize(width: 600, height: 440), name: "command-palette", output: output)

        let patch = PatchLine.parse("""
        @@ -10,7 +10,8 @@ struct Workspace {
             let sessions: [Session]
        -    var layout: Layout = .grid
        -    var focused: Session?
        +    var layout: LayoutTree = LayoutTree()
        +    /// The tile with keyboard focus.
        +    var focused: Session.ID?
             func arrange() {
        -        grid.reflow()
        +        layout.reconcile(visible: sessions.map(\\.id), in: bounds)
             }
        """)
        let file = "Sources/Workspace/Workspace.swift"
        try capture(VStack(spacing: 0) {
                        DiffFileHeader(path: file, added: 4, removed: 3)
                        DiffText(lines: patch, sideBySide: false, commented: [12], onComment: { _ in })
                    }
                    .frame(width: 520, height: 270), size: NSSize(width: 520, height: 270), name: "diff-unified", output: output)
        try capture(VStack(spacing: 0) {
                        DiffFileHeader(path: file, added: 4, removed: 3)
                        DiffText(lines: patch, sideBySide: true, commented: [], onComment: { _ in })
                    }
                    .frame(width: 720, height: 290), size: NSSize(width: 720, height: 290), name: "diff-split", output: output)

        try capture(QuickAskView(store: store, dismiss: {}), size: NSSize(width: 640, height: 130),
                    name: "quick-ask", output: output)

        try capture(SettingsView(pane: .general, signIn: { _ in }), size: NSSize(width: 560, height: 360),
                    name: "settings", output: output)
        for (name, facts) in [("settings-cloud", CloudSetupFacts()),
                              ("settings-cloud-ready", CloudSetupFacts(hasBoatKey: true, sshKey: .ready, hasClaudeToken: true, hasGitHubCLI: true, spentToday: 0.12))] {
            let cloud = CloudSettingsView(setup: CloudSetup(preview: facts), connectClaude: {}, newCloudAgent: {}).background(Tone.floor)
            try capture(cloud, size: NSSize(width: 560, height: fittingHeight(cloud, width: 560, max: 1000)), name: name, output: output)
        }
        try capture(PhoneModePopover(since: Date(timeIntervalSinceReferenceDate: 813_402_000), turnOff: {}),
                    size: NSSize(width: 300, height: 170), name: "phone-mode", output: output)

        var draft = NewSessionDraft()
        draft.kind = .codex
        draft.label = "feature-lab"
        draft.cwd = "/workspace/atlas"
        draft.worktree = true
        try capture(NewSessionView(draft: draft, recentDirectories: ["/workspace/atlas", "/workspace/api"], defaultName: "alpha",
                                   onCreate: { _ in }, onCancel: {}),
                    size: NSSize(width: 584, height: 710), name: "new-session", output: output)
        try capture(EmptyStateView(), size: NSSize(width: 420, height: 760),
                    name: "empty-narrow", output: output)
        try capture(EmptyStateView(), size: NSSize(width: 1060, height: 760),
                    name: "empty-wide", output: output)
        try capture(SumiPlanBoard(plan: store.sumiBrain.plan, select: { _ in }),
                    size: NSSize(width: 380, height: 360), name: "sumi-plan-board", output: output)
        try captureLink(output)
        try capture(NothingOnCanvasView(), size: NSSize(width: 720, height: 420),
                    name: "nothing-on-canvas", output: output)
        try capture(StandupView(store: store, dismiss: {}), size: NSSize(width: StandupView.width, height: 336),
                    name: "standup", output: output)
        // As tall as its content (up to the popover's own cap), so a new row never gets cut off.
        let machine = MachinePopover(store: store, preview: machinePreview())
        try capture(machine, size: NSSize(width: MachinePopover.width, height: fittingHeight(machine, width: MachinePopover.width, max: 620)),
                    name: "machine", output: output)
        try capture(WorktreeCleanupView(repoRoots: [], inUse: [], preview: worktreePreview(), onDone: {}),
                    size: NSSize(width: 760, height: 480), name: "worktree-cleanup", output: output)
        let now = Date()
        let boxes = [
            BoxRow(id: "a", project: "web", boxID: "bx_a", state: .running, agents: ["alpha", "bravo"], dollarsToday: 0.21, loss: .work(BoxWork(unpushed: 3, changed: 2, checkedAt: now))),
            BoxRow(id: "b", project: "api", boxID: "bx_b", state: .stopped(now), agents: [], dollarsToday: 0, loss: .nothingSeen(now)),
        ]
        try capture(BoxListView(preview: boxes, onDone: {}).background(Tone.floor), size: NSSize(width: 760, height: 420), name: "cloud-boxes", output: output)
        let offer = SwarmOffer(SwarmTerms(helpers: 12, boxes: 2, dollars: 0.5), mostBoxes: 3, mostDollars: 1)
        try capture(SwarmTermsView(offer: offer).background(Tone.floor), size: NSSize(width: 320, height: 110), name: "swarm-terms", output: output)
        try captureStartup(output)
        try captureApprovals(output)
        try captureWorkspace(store: store, output: output)
        try captureWorkspace(store: SessionStore(previewSessions: []), output: output,
                             name: "workspace-empty", showInspector: false, captureNarrow: false)
    }

    /// v2 coordination state the new surfaces show: Sumi's plan, the team board, remembered
    /// answers and a queued message.
    private func v2State(_ store: SessionStore, sessions: [TerminalSession]) {
        var plan = SumiPlan()
        plan.goal = "Ship the workspace refresh"
        _ = plan.upsert([
            PlanTask(id: "t1", title: "Polish workspace layout", owner: "design-system", status: .done, note: "finished: 42 checks"),
            PlanTask(id: "t2", title: "Validate API contracts", owner: "api-contracts", deps: ["t1"], status: .running),
            PlanTask(id: "t3", title: "Navigation refresh", owner: "navigation", deps: ["t1"], status: .done),
            PlanTask(id: "t4", title: "Write the release notes", deps: ["t2", "t3"], folder: "/workspace/atlas"),
        ])
        store.sumiBrain.plan = plan
        let builder = sessions[0], waiting = sessions[1]
        var board = TeamBoard()
        board.loaded = true
        _ = board.claim(["components/workspace.tsx"], owner: builder.id, label: builder.label, until: Date().addingTimeInterval(1800))
        _ = board.claim(["api/**/*.ts"], owner: waiting.id, label: waiting.label, until: Date().addingTimeInterval(1800))
        board.add(BoardNote(author: "api-contracts", text: "Empty responses now return 204, not 200 with []. Update callers.",
                            date: Date().addingTimeInterval(-600)))
        board.add(BoardNote(author: "design-system", text: "Workspace grid gap is 8pt everywhere; use Space.s.",
                            date: Date().addingTimeInterval(-120)))
        store.agentTools.boards["/workspace/atlas"] = board
        store.sumiBrain.approvals.learn(project: "/workspace/atlas", key: "Bash(pnpm test)", answer: .always)
        store.sumiBrain.approvals.learn(project: "/workspace/atlas", key: "Bash(git status)", answer: .approve)
        let framed = "Rebase on main before running the suite"
        waiting.store = store
        waiting.post(framed, from: MessageSender(builder))
        let navigation = sessions[2], now = Date()
        store.sentMessages.record(.init(messageID: "c3", target: navigation.label, preview: "Navigation tokens moved to Space.s; pull before editing",
                                        sentAt: now.addingTimeInterval(-540), outcome: .delivered, updatedAt: now.addingTimeInterval(-530)),
                                  from: builder.id)
        store.sentMessages.record(.init(messageID: "m2", target: "release-notes", preview: "Hold the notes until the API lands",
                                        sentAt: now.addingTimeInterval(-1500), outcome: .dropped("@release-notes was closed"),
                                        updatedAt: now.addingTimeInterval(-1200)),
                                  from: builder.id)
    }

    /// Agents in their first moments: starting, waiting on folder trust, exited before their
    /// prompt, and crash-looping. The one already up shows no startup line.
    private func captureStartup(_ output: URL) throws {
        let starting = sample("fresh-start", kind: .claude, branch: "feat/search", state: .starting)
        let trust = sample("new-folder", kind: .claude, branch: "feat/billing", state: .needsInput(TerminalSession.trustReason))
        let exited = sample("broken-config", kind: .codex, branch: "feat/export", state: .exited(1))
        let looping = sample("flaky-hooks", kind: .claude, branch: "feat/hooks", state: .exited(1))
        let ready = sample("ready", kind: .claude, branch: "feat/ready", state: .idle)
        let sessions = [starting, trust, exited, looping, ready]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        store.startupHealth.sawReady(ready.id, startedAt: ready.createdAt)
        let now = Date()
        for _ in 0...StartupHealth.loopExits { store.startupHealth.sawExit(looping.id, startedAt: now, at: now) }
        // At the sidebar's narrowest, with usage meters: the footer's machine button still fits.
        store.rateLimits = RateLimits(fiveHourPercent: 34, fiveHourResets: now.addingTimeInterval(7200),
                                      sevenDayPercent: 12, sevenDayResets: now.addingTimeInterval(86400 * 3))
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 280, height: 720),
                    name: "sidebar-startup", output: output)
    }

    /// Requests too long for the card: closed, opened, and the first of two in line.
    private func captureApprovals(_ output: URL) throws {
        let long = sample("release-build", kind: .claude, branch: "feat/release", state: .working)
        let first = sample("two-waiting", kind: .claude, branch: "feat/search", state: .working)
        let sessions = [long, first]
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        sessions.forEach { $0.store = store }
        let command = "cd /workspace/atlas\npnpm install --frozen-lockfile\npnpm build\npnpm test\ntar -czf build.tgz dist\n"
            + "ls -la dist\necho packed\npnpm lint\nrm -rf dist node_modules\ngit status --short\necho done"
        store.registerApproval(for: long, source: "claude", payload: try permission(command)) { _ in }
        store.registerApproval(for: first, source: "claude", payload: try permission("pnpm test --filter search")) { _ in }
        store.registerApproval(for: first, source: "claude", payload: try permission("pnpm lint")) { _ in }
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 620),
                    name: "sidebar-approvals", output: output)
        let request = try XCTUnwrap(long.pendingDetail)
        try capture(RequestText(request: request, open: .constant(true)).padding(Space.m).background(Tone.raised),
                    size: NSSize(width: 300, height: 260), name: "approval-opened", output: output)
    }

    private func permission(_ command: String) throws -> String {
        let payload: [String: Any] = ["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": command]]
        return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
    }

    private func machinePreview() -> (readout: MachineReadout, trend: MachineReadout.Trend?, orphans: [OrphanProcess]?) {
        var readout = MachineReadout()
        readout.takoBytes = 812 << 20
        readout.uptime = 26 * 3600
        readout.freeBytes = 9_400 << 20
        readout.totalBytes = 32 << 30
        readout.browser = (true, 6, 640 << 20)
        readout.agentCount = 3
        readout.agentBytes = 2_150 << 20
        readout.topAgents = [("design-system", 1_020 << 20), ("api-contracts", 730 << 20), ("navigation", 400 << 20)]
        readout.helpers = [("navigation", 11), ("design-system", 3), ("api-contracts", 3)]
        let orphan = OrphanProcess(pid: 48211, pgid: 48211, start: UInt64(Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1_000_000),
                                   command: "node /workspace/atlas/node_modules/.bin/vite --port 5174", memory: 182 << 20,
                                   why: "its terminal @web closed")
        return (readout, MachineReadout.Trend(start: 520 << 20, peak: 904 << 20, growing: false), [orphan])
    }

    private func worktreePreview() -> (entries: [WorktreeEntry], recent: [(date: Date, text: String)]) {
        let now = Date(), root = "/workspace/atlas", base = root + "/.claude/worktrees/"
        let unmerged = WorkAtRisk(uncommitted: 0, unmerged: 3), clean = WorkAtRisk(uncommitted: 0, unmerged: 0)
        func entry(_ name: String, _ branch: String, merged: Bool = false, dirty: Bool = false, inUse: Bool = false,
                   _ facts: WorktreeJanitor.Facts, usedBy: String? = nil) -> WorktreeEntry {
            WorktreeEntry(path: base + name, branch: branch, repoRoot: root, merged: merged, dirty: dirty, inUse: inUse,
                          decision: WorktreeJanitor.decision(facts, usedBy: usedBy, now: now))
        }
        let entries = [
            entry("design-system", "feat/interface", inUse: true, .init(inUse: true), usedBy: "design-system"),
            entry("search", "feat/search", dirty: true, .init(dirty: true, risk: unmerged)),
            entry("billing", "feat/billing", .init(risk: unmerged, idleSince: now.addingTimeInterval(-2 * 86400))),
            entry("old-spike", "spike/grid", merged: true, .init(risk: clean)),
            entry("export", "feat/export", .init(lock: .held(51207), risk: unmerged)),
        ]
        let recent = [(date: now.addingTimeInterval(-3 * 3600), text: "archived ~/workspace/atlas/.claude/worktrees/menu (nothing left to lose): archived"),
                      (date: now.addingTimeInterval(-26 * 3600), text: "lock cleared: ~/workspace/atlas/.claude/worktrees/ui-pass: its lock's pid 4411 is gone")]
        return (entries, recent)
    }

    private var inertActions: SessionActions {
        SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in },
                       close: { _ in }, review: { _ in })
    }

    private func fixtures() -> [TerminalSession] {
        let now = Date()
        let builder = sample("design-system", kind: .claude, branch: "feat/interface", state: .working)
        builder.agentStatus = "Refining the workspace experience"
        builder.activity = "Edit: components/workspace.tsx"
        builder.usage = UsageSnapshot(costUSD: 0.84, contextPercent: 34, model: "Opus")
        builder.tasks = TaskProgress(subjects: ["layout": "Polish workspace layout", "tests": "Check keyboard navigation"],
                                     completed: ["layout"], order: ["layout", "tests"])
        builder.spec.agentSessionId = "84c601df-792d-4af1-9d19-ff863c0dd4e7"
        builder.runningSubagents = ["a1": Subagent(type: "Explore", startedAt: now.addingTimeInterval(-150)),
                                    "a2": Subagent(type: "code-reviewer", startedAt: now.addingTimeInterval(-40))]
        builder.timeline = [
            TimelineEvent(date: now.addingTimeInterval(-240), kind: .prompt, text: "Make the workspace feel focused, clear, and fast."),
            TimelineEvent(date: now.addingTimeInterval(-180), kind: .edit, text: "Updated workspace layout and spacing."),
            TimelineEvent(date: now.addingTimeInterval(-120), kind: .tool, text: "pnpm test --filter workspace"),
            TimelineEvent(date: now.addingTimeInterval(-90), kind: .test, text: "Tests passed · 42 checks"),
            TimelineEvent(date: now.addingTimeInterval(-30), kind: .edit, text: "Refining keyboard navigation and focus states."),
        ]
        builder.lastViewedAt = now.addingTimeInterval(-200)
        terminalPixels(builder, lines: [
            ("claude · design-system", .accent),
            ("", .normal),
            ("› Refine the workspace experience", .normal),
            ("", .normal),
            ("  ✓ Workspace layout and spacing", .success),
            ("  ✓ Clearer session states", .success),
            ("  ✓ 42 checks passed", .success),
            ("", .normal),
            ("  Editing components/workspace.tsx", .normal),
            ("  Reviewing keyboard focus behavior…", .muted),
        ])

        let waiting = sample("api-contracts", kind: .codex, branch: "feat/api", state: .needsInput("Run the API test suite?"))
        waiting.agentStatus = "Ready to verify the API changes"
        let call = PendingToolCall(tool: "Bash", input: ["command": "pnpm test --filter api"], cwd: nil, workspace: nil)
        waiting.pendingRequest = call.summary
        waiting.pendingCall = call
        // Handed to Sumi, so its card shows the Sumi tag.
        waiting.delegation = Delegation(scope: .turn, note: "prefer pnpm")
        terminalPixels(waiting, lines: [
            ("codex · api-contracts", .accent),
            ("", .normal),
            ("  Updated API response validation.", .normal),
            ("  Added coverage for empty responses.", .normal),
            ("", .normal),
            ("  Approval requested", .attention),
            ("  pnpm test --filter api", .normal),
            ("", .normal),
            ("  Waiting for your decision.", .muted),
        ])

        let review = sample("navigation", kind: .claude, branch: "feat/navigation", state: .idle)
        review.summary = "Navigation refresh ready for review"
        review.readyForReview = true
        review.finishedUnseen = true
        review.diffStat = DiffStat(added: 142, removed: 38, files: 5)
        review.testEvidence = TestEvidence(passed: true, summary: "42 checks passed", date: now)
        terminalPixels(review, lines: [
            ("claude · navigation", .accent),
            ("", .normal),
            ("  ✓ Navigation refresh complete", .success),
            ("", .normal),
            ("  5 files changed  ·  +142 −38", .normal),
            ("  42 checks passed", .success),
            ("", .normal),
            ("  Ready for your review.", .muted),
        ])

        var serverSpec = LaunchSpec(label: "atlas-web", kind: .server, cwd: "/workspace/atlas", command: "pnpm dev")
        serverSpec.port = 5173
        let server = TerminalSession(spec: serverSpec, resume: false)
        server.ports = [5173]
        server.git = GitInfo(project: "atlas", branch: "main", root: "/workspace/atlas", isWorktree: false, mainRoot: "/workspace/atlas")
        return [builder, waiting, review, server]
    }

    private func sample(_ label: String, kind: SessionKind, branch: String, state: AgentState) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: kind, cwd: "/workspace/atlas")
        spec.baseBranch = "main"
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "visual fixture", force: state)
        session.git = GitInfo(project: "atlas", branch: branch, root: "/workspace/atlas", isWorktree: true, mainRoot: "/workspace/atlas")
        return session
    }

    private enum TerminalTone { case normal, muted, accent, success, attention }

    /// Inert text stands in for terminal pixels while the native production tile stays intact.
    private func terminalPixels(_ session: TerminalSession, lines: [(String, TerminalTone)]) {
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 18, height: 18)
        text.translatesAutoresizingMaskIntoConstraints = false
        let content = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        for (line, tone) in lines {
            let color: NSColor
            switch tone {
            case .normal: color = Theme.terminalForeground
            case .muted: color = Ink.muted
            case .accent: color = Ink.accent
            case .success: color = NSColor(Palette.running)
            case .attention: color = NSColor(Palette.attention)
            }
            content.append(NSAttributedString(string: line + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]))
        }
        text.textStorage?.setAttributedString(content)
        session.surface.addSubview(text)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: session.surface.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: session.surface.trailingAnchor),
            text.topAnchor.constraint(equalTo: session.surface.topAnchor),
            text.bottomAnchor.constraint(equalTo: session.surface.bottomAnchor),
        ])
    }

    private func captureWorkspace(store: SessionStore, output: URL, name: String = "workspace",
                                  showInspector: Bool = true, captureNarrow: Bool = true) throws {
        // The production controller uses autosaved geometry. Restore only its geometry keys.
        let defaults = UserDefaults.standard
        let prior = defaults.dictionaryRepresentation().filter { geometryKey($0.key) }
        defer {
            for key in defaults.dictionaryRepresentation().keys where geometryKey(key) {
                if let value = prior[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        let controller = MainWindowController(store: store)
        let window = try XCTUnwrap(controller.window)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1440, height: 900))
        defer {
            (window.contentViewController as? NSSplitViewController)?.splitView.autosaveName = nil
            window.setFrameAutosaveName("")
            window.delegate = nil
            window.close()
        }
        for session in store.sessions { store.onSurfaceChange?(session) }
        store.onStatusChange?()
        settle(window.contentView)
        if showInspector {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                controller.toggleInspector()
            }
            settle(window.contentView)
        }
        let content = try XCTUnwrap(window.contentView)
        settle(content.superview)
        try validateWorkspaceLayout(controller)
        // The theme frame includes the real toolbar and titlebar in this view-based capture.
        try write(content.superview ?? content, name: name, output: output)

        if captureNarrow {
            if showInspector {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    controller.toggleInspector()
                }
                settle(content)
            }
            window.setContentSize(NSSize(width: 780, height: 600))
            settle(content.superview)
            try validateWorkspaceLayout(controller)
            try write(content.superview ?? content, name: name + "-narrow", output: output)
        }
    }

    private func validateWorkspaceLayout(_ controller: MainWindowController) throws {
        let split = try XCTUnwrap(controller.window?.contentViewController as? NSSplitViewController)
        let bounds = split.splitView.bounds.insetBy(dx: -1, dy: -1)
        for item in split.splitViewItems where !item.isCollapsed {
            let frame = item.viewController.view.frame
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThan(frame.width, 0)
            XCTAssertGreaterThan(frame.height, 0)
            XCTAssertTrue(bounds.contains(frame), "Visible pane escapes the workspace: \(frame)")
        }
        for tile in descendants(of: TileView.self, in: split.view) where !tile.isHidden {
            let frame = tile.frame
            XCTAssertTrue(frame.width.isFinite && frame.height.isFinite)
            XCTAssertGreaterThanOrEqual(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.height, 0)
            let parent = try XCTUnwrap(tile.superview)
            XCTAssertTrue(parent.bounds.insetBy(dx: -1, dy: -1).contains(frame),
                          "Visible terminal escapes its canvas: \(frame)")
        }
    }

    private func descendants<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        var matches: [T] = []
        for child in root.subviews {
            if let match = child as? T { matches.append(match) }
            matches.append(contentsOf: descendants(of: type, in: child))
        }
        return matches
    }

    private func geometryKey(_ key: String) -> Bool {
        key.contains("TakoMain") || key.contains("KuronamiWorkspace.v3")
    }

    private func capture<Content: View>(_ view: Content, size: NSSize, name: String, output: URL) throws {
        // The panes' fill comes from their AppKit backing in the app; stand in for it here so a
        // capture isn't transparent.
        // Glass is composited by the window server, which an offscreen capture never reaches: it
        // came out as a blank white sheet. Captures draw floating surfaces solid.
        let host = NSHostingView(rootView: view.background(Tone.deep).environment(\.colorScheme, .dark)
            .environment(\.solidSurfaces, true))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.deep
        window.contentView = host
        defer { window.close() }
        // Offscreen windows are never ordered front, made key, or activated.
        settle(host)
        try write(host, name: name, output: output)
    }

    /// The height a view asks for at `width`, capped at `max`.
    private func fittingHeight<Content: View>(_ view: Content, width: CGFloat, max: CGFloat) -> CGFloat {
        let probe = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        probe.frame = NSRect(x: 0, y: 0, width: width, height: max)
        settle(probe)
        let height = probe.fittingSize.height
        return height > 0 ? min(height, max) : max
    }

        private func settle(_ view: NSView?) {
        for _ in 0..<12 {
            view?.needsLayout = true
            view?.layoutSubtreeIfNeeded()
            view?.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
    }

    private func write(_ view: NSView, name: String, output: URL) throws {
        XCTAssertGreaterThan(view.bounds.width, 0, "\(name) has no width")
        XCTAssertGreaterThan(view.bounds.height, 0, "\(name) has no height")
        // Always 2x, whatever display the test runs on, so captures are sharp in the README.
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                                   pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                                  "\(name) has no bitmap")
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(view.bounds.width))
        XCTAssertGreaterThanOrEqual(image.pixelsHigh, Int(view.bounds.height))
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1_000, "\(name) capture is unexpectedly empty")
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }

    /// Tako Link: Settings with a friend paired and one nearby mid-pairing, and the dock's panel
    /// with an answer waiting for approval and the conversation so far.
    private func captureLink(_ output: URL) throws {
        let link = TakoLink(directory: nil)
        link.setEnabled(true)
        link.setName("Nikshep")
        link.addPeer(name: "Alex", key: LinkIdentity.generate().publicKey)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        link.showPreview(nearby: [TakoLink.Nearby(name: "Sam", fingerprint: "5a3e00c1d2e3f405", endpoint: endpoint)],
                         pairing: TakoLink.Pairing(name: "Sam", fingerprint: "5a3e00c1d2e3f405", code: "482913", phase: .comparing, incoming: true))
        try capture(LinkSettings(link: link), size: NSSize(width: 560, height: 560), name: "link-settings", output: output)

        let alex = link.peers[0]
        link.showPreview(nearby: [], pairing: nil)
        link.inbox = [
            LinkInboxItem(id: "q-1", peerName: "Alex", kind: .ask, text: "Is the auth refactor on main yet? I want to rebase the billing branch.",
                          requestID: "r-1", incoming: true),
        ]
        link.approvals = [LinkApproval(id: "m-2", peer: alex, message: LinkMessage(kind: .answer, id: "m-2",
            text: "Not yet: @api is on the last two files of the auth refactor, tests green so far. Expect it on main in about an hour.",
            requestID: "q-1"))]
        try capture(LinkPanel(link: link, send: { _, _ in nil }, deny: { _ in }), size: NSSize(width: 380, height: 330),
                    name: "link-panel", output: output)
    }
}
