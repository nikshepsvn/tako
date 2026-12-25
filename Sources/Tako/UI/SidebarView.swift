import SwiftUI

/// Agents grouped by project, in creation order so nothing moves under your hand. Each row says
/// one thing: what the agent is doing, or what it needs from you. Everything else lives in the
/// inspector.
struct SidebarView: View {
    @ObservedObject var store: SessionStore
    let actions: SessionActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsClosed = false

    var body: some View {
        VStack(spacing: 0) {
            SidebarTopBar(toggle: actions.toggleSidebar)
            Composer(place: ComposerPlace(store), actions: actions)
                .equatable()
                .padding(.horizontal, Space.m)
                .padding(.bottom, Space.m)
            Hairline()
            if store.phoneModeCameBack, let since = store.phoneModeSince {
                PhoneModeReturnedRow(since: since) { store.setPhoneMode(false) }
                    .padding([.horizontal, .top], Space.s)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Space.xxs) {
                        if !store.interruptedSessions.isEmpty {
                            InterruptedRow(labels: store.interruptedSessions.map(\.label),
                                           resume: { store.continueInterrupted() }, dismiss: { store.dismissInterrupted() })
                                .padding(.top, Space.m)
                        }
                        ForEach(store.projects, id: \.name) { project in
                            header(project.name, count: project.agents.count)
                            ForEach(project.agents) { session in
                                AgentRow(session: session, store: store, actions: actions)
                                    .id(session.id)
                                ForEach(store.chromeHelpers(ownedBy: session)) { helper in
                                    AgentRow(session: helper, store: store, actions: actions).id(helper.id).padding(.leading, Space.l)
                                }
                                ForEach(store.browsers(ownedBy: session)) { browser in
                                    UtilityRow(session: browser, store: store, actions: actions, nested: true).id(browser.id)
                                }
                            }
                        }
                        if !store.looseBrowsers.isEmpty {
                            header("Browsers", count: store.looseBrowsers.count)
                            ForEach(store.looseBrowsers) { UtilityRow(session: $0, store: store, actions: actions).id($0.id) }
                        }
                        if !store.utilities.isEmpty {
                            header("Servers and shells", count: store.utilities.count)
                            ForEach(store.utilities) { UtilityRow(session: $0, store: store, actions: actions).id($0.id) }
                        }
                        if !store.recentlyClosed.isEmpty { recentlyClosed }
                        if store.sessions.isEmpty && store.recentlyClosed.isEmpty && !store.restoration.isUnderWay {
                            Text("Agents you start appear here, grouped by project.")
                                .font(Typeface.callout)
                                .foregroundStyle(Tone.muted)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Space.s)
                                .padding(.top, Space.l)
                        }
                    }
                    .padding(.horizontal, Space.s)
                    .padding(.bottom, Space.l)
                }
                .scrollIndicators(.never)
                .onChange(of: store.selectedID) { _, id in
                    guard let id else { return }
                    withAnimation(Motion.animation(reduceMotion)) { proxy.scrollTo(id) }
                }
            }
            SidebarFooter(facts: FooterFacts(store), store: store, actions: actions)
                .equatable()
        }
        // The top bar takes the titlebar band itself; the fill is the AppKit backing's (the theme's).
        .ignoresSafeArea(.container, edges: .top)
        .foregroundStyle(Tone.text)
        .tint(Palette.accent)
    }

    private func header(_ title: String, count: Int) -> some View {
        SectionHeader(title) { Text(String(count)).monospacedDigit() }
            .padding(.horizontal, Space.s)
            .padding(.top, Space.l)
            .padding(.bottom, Space.xs)
    }

    private var recentlyClosed: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Button {
                withAnimation(Motion.animation(reduceMotion, Motion.quick)) { showsClosed.toggle() }
            } label: {
                SectionHeader("Recently closed") {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showsClosed ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, Space.s)
            .padding(.top, Space.l)
            .padding(.bottom, Space.xs)
            if showsClosed {
                // The sidebar shows the latest few; Sumi can reach the rest.
                ForEach(store.recentlyClosed.prefix(15)) { spec in
                    ClosedRow(spec: spec) { store.reopen(spec) }
                }
                Button("Clear List") { store.forgetClosed() }
                    .buttonStyle(.plain)
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
                    .padding(.horizontal, Space.s)
                    .padding(.top, Space.xs)
            }
        }
    }
}

// MARK: - Rows

/// How many times agent rows ran their body: one integer, read by the test that keeps a store
/// change from redrawing rows it doesn't concern.
@MainActor
enum SidebarRenderCounter {
    static var agentRows = 0
    /// The composer's and the footer's together.
    static var chrome = 0
}

/// What pressing a row does. The session and store rather than a closure over them: a closure is
/// new every time its row redraws, and would rebuild everything `RowChrome` puts around it.
private struct RowPress {
    var session: TerminalSession?
    var store: SessionStore?
    var other: (() -> Void)?

    @MainActor func perform() {
        if let session { store?.select(session) }
        other?()
    }
}

/// The row behind a session: selection fill, hover, click, context menu.
private struct RowChrome: ViewModifier {
    let selected: Bool
    var waiting = false
    let press: RowPress
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Radius.row, style: .continuous) }
    private var rowFill: Color { selected || waiting ? Tone.raised : hovering ? Tone.surface : .clear }

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.s - 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowFill, in: shape)
            // A waiting row lifts off the list like a card: a warm tint, a thin attention hairline
            // and a soft shadow. Every other row stays flat.
            .background(Palette.attention.opacity(waiting ? 0.06 : 0), in: shape)
            .overlay(shape.strokeBorder(Palette.attention.opacity(0.5), lineWidth: Size.hairline).opacity(waiting ? 1 : 0))
            .shadow(color: Tone.shadow.opacity(waiting ? 0.35 : 0), radius: 8, y: 3)
            .zIndex(waiting ? 1 : 0)
            .contentShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .onHover { hovering = $0 }
            .onTapGesture { press.perform() }
            // Reached with Tab like a button, when macOS has keyboard navigation on. A click never
            // takes the focus, which belongs to the terminal.
            .focusable(interactions: .activate)
            .focused($focused)
            .focusEffectDisabled()
            .overlay(shape.strokeBorder(focused ? Tone.focus : .clear))
            .onKeyPress(keys: [.return, .space], phases: .down) { _ in
                press.perform()
                return .handled
            }
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default) { press.perform() }
    }
}

/// The model an agent runs. The name and state matter more: without room for all of it, it goes.
private struct ModelTag: View {
    let model: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(model).font(Typeface.micro).foregroundStyle(Tone.faint).lineLimit(1).fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }
    }
}

struct AgentRow: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    @State private var answerError: String?

    private var selected: Bool { store.selectedID == session.id }

    var body: some View {
        let _ = SidebarRenderCounter.agentRows += 1
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                AgentAvatar(kind: session.kind, dimmed: isExited)
                Text(session.label)
                    .font(Typeface.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let badge = session.cloudBadge { CloudSessionBadge(status: badge) }
                if let risk = session.atRisk {
                    // A branch, not a dot: the unread dot beside it differed only by color.
                    Image(systemName: "arrow.triangle.branch")
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(Palette.attention)
                        .help(risk.headline(base: session.spec.baseBranch) + ". Closing it will ask first.")
                        .accessibilityLabel("Has work that isn't merged")
                }
                Spacer(minLength: Space.xs)
                if session.cloudMoveTarget == nil, let model = session.modelInUse { ModelTag(model: model) }
                if session.unread {
                    Circle().fill(Palette.accent).frame(width: 6, height: 6).accessibilityLabel("Unread")
                }
                if (session.cloudMoveTarget == nil && session.cloudMoveIssue == nil) || session.state.needsAttention {
                    StateLabel(session: session)
                }
            }
            Group {
                if let exit = startupExit {
                    StartupExitCard(session: session, reason: exit, restart: { actions.restart(session) })
                } else if session.state.needsAttention {
                    if let screen = startupScreen {
                        Text("Waiting on " + screen).font(Typeface.callout).foregroundStyle(Palette.attention).lineLimit(1)
                    }
                    if let expired = session.expiredRequest {
                        ExpiredRequestNote(expired: expired, compact: true) { store.select(session) }
                    }
                    ApprovalStrip(session: session, store: store, actions: actions, error: answerError, answer: answer)
                } else if session.cloudMoveIssue == nil, let line = detailLine {
                    Text(line.text)
                        .font(line.mono ? Typeface.codeSmall : Typeface.callout)
                        .foregroundStyle(line.color)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                if let issue = session.cloudMoveIssue, session.cloudMoveTarget == nil {
                    CloudMoveNotice(session: session, store: store, issue: issue)
                }
                if session.limitStop != nil || session.signInNeeded { LimitActions(session: session, store: store) }
                badges
                ChromeHelperStrip(session: session, helpers: store.chromeHelpers)
            }
            .padding(.leading, Size.avatar + Space.s)
            HelpersLine(session: session)
        }
        .modifier(RowChrome(selected: selected, waiting: session.state.needsAttention, press: RowPress(session: session, store: store)))
        .contextMenu {
            if session.isChromeHelper { ChromeHelperMenu(session: session) } else { SessionMenu(session: session, actions: actions) }
        }
        .opacity(session.isMinimized ? 0.6 : 1)
        .help(tooltip)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(session.cloudAwareReadout)
        .accessibilityActions {
            if let issue = session.cloudMoveIssue, session.cloudMoveTarget == nil {
                if !issue.connecting {
                    if let title = issue.signInAction(for: session, in: store) {
                        Button(title) { store.openMoveLogin(session) }
                    }
                    if SessionStore.canOfferMove(session, toCloud: !session.spec.isCloud, connected: CloudAvailability.shared.canMove) {
                        Button("Retry Move") { store.requestCloudMove(session, toCloud: !session.spec.isCloud) }
                    }
                }
                Button("Dismiss move notice") { session.cloudMoveIssue = nil }
            }
            if asksPermission {
                Button(session.pendingPlan != nil ? "Approve Plan" : session.asksTrust ? "Trust Folder" : "Allow") { answer(.approve) }
                Button(session.pendingPlan != nil ? "Keep Planning" : "Deny") { answer(.deny) }
                Button("Show") { store.select(session) }
            }
        }
    }

    /// The row shows Allow and Deny: waiting, and not on a question or a dead start.
    private var asksPermission: Bool {
        session.state.needsAttention && startupExit == nil && (session.pendingQuestion == nil || session.pendingPlan != nil || session.asksTrust)
    }

    private func answer(_ choice: PromptAnswer) {
        let reason = choice == .deny && session.pendingPlan != nil ? "Keep planning; the user wants to refine the plan before you start." : nil
        switch store.pressAnswer(session, choice, reason: reason) {
        case .success: answerError = nil
        case .failure(let failure):
            answerError = failure.description
            store.select(session)
        }
    }

    private var isExited: Bool {
        if case .exited = session.state { return true }
        return false
    }

    /// Before this start of the agent first reached its prompt. Once it has, the startup lines
    /// are gone for good (until a restart).
    private var inStartup: Bool {
        session.kind.isAgent && !store.startupHealth.reachedReady(session.id, startedAt: session.createdAt)
    }

    /// A screen only the user can get it past (trusting the folder, signing in, one Tako
    /// doesn't know), named the way a person would.
    private var startupScreen: String? {
        guard inStartup, case .needsInput(let reason) = session.state, TerminalSession.isUsersOwn(reason) else { return nil }
        if reason == TerminalSession.trustReason { return "folder trust" }
        if reason == TerminalSession.accountReason { return "the account question" }
        if reason.hasPrefix("Sign in to ") { return "sign-in to " + reason.dropFirst("Sign in to ".count) }
        return "a startup screen"
    }

    /// Why it stopped, when it stopped before ever reaching its prompt.
    private var startupExit: String? {
        guard inStartup, case .exited(let why) = store.startupOutcome(session) else { return nil }
        return why
    }

    /// The one line under the name: what it's doing now, else what it last said.
    private var detailLine: (text: String, mono: Bool, color: Color)? {
        if let step = session.cloudMoveStep { return (step, false, Palette.working) }
        switch session.state {
        case .failed(let reason):
            if let resume = session.resumeAt { return (LimitActions.waiting(until: resume), false, Tone.muted) }
            return (session.limitStop?.text() ?? reason, false, Palette.failed)
        case .exited(let code):
            return (code == 0 ? "Agent exited · shell open" : "Agent exited (code \(code)) · shell open", false, Tone.faint)
        case .starting: return (session.isWaking ? "Waking…" : "Starting…", false, Tone.faint)
        case .idle, .working:
            if let note = session.boxNote { return (note, false, Palette.failed) }
            if session.state == .working, let activity = session.activity { return (activity, true, Tone.muted) }
        default: break
        }
        if let resume = session.resumeAt {
            return (LimitActions.waiting(until: resume), false, Tone.muted)
        }
        if let stop = session.limitStop { return (stop.text(), false, Palette.failed) }
        if let text = session.agentStatus ?? session.summary { return (text, false, Tone.muted) }
        guard session.state == .idle else { return nil }
        return ("Ready for a task", false, Tone.faint)
    }

    @ViewBuilder private var badges: some View {
        let queued = session.pendingMessages.count
        let stat: DiffStat? = session.diffStat
        let review: DiffStat? = session.readyForReview && (stat?.files ?? 0) > 0 ? stat : nil
        let racing = store.raceSiblings(of: session).count
        let overlap = session.overlapBadge
        let delegation = session.delegation
        let looping = store.startupHealth.isCrashLooping(session.id, now: Date())
        if review != nil || queued > 0 || racing > 0 || overlap != nil || delegation != nil || session.isMinimized || looping {
            HStack(spacing: Space.xs) {
                if looping {
                    Tag(text: "Crash-looping", tint: Palette.failed)
                        .help("Exited soon after starting \(store.startupHealth.quickExitCount(session.id, now: Date()))× in the last hour. Read its terminal before restarting it again.")
                }
                if session.isMinimized {
                    Tag(text: "Parked").help("Minimized off the canvas. Click to bring it back.")
                }
                if let delegation {
                    // Indigo, like any work in progress: vermilion on a chip read as a failure.
                    Tag(text: "Sumi", tint: Palette.working).help(delegation.help)
                }
                if let overlap {
                    Tag(text: overlap.title, tint: Palette.attention).help(overlap.detail)
                }
                if racing > 0 {
                    Tag(text: "Racing \(racing + 1)")
                        .help("Started with \(racing) other agent\(racing == 1 ? "" : "s") on the same task. Right-click → Pick This One to keep its work.")
                }
                if let review {
                    Button { actions.review(session) } label: {
                        HStack(spacing: Space.xs) {
                            Text("Review")
                            DiffCount(added: review.added, removed: review.removed)
                        }
                        .font(Typeface.micro)
                        .padding(.horizontal, Space.xs + 1)
                        .padding(.vertical, 1)
                        .background(Palette.running.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .foregroundStyle(Palette.running)
                    }
                    .buttonStyle(.plain)
                    .help("Review \(review.files) changed file\(review.files == 1 ? "" : "s") (⌥⌘R)")
                }
                if queued > 0 { QueuedTag(session: session) }
            }
        }
    }

    private var tooltip: String {
        var lines = [session.kind.displayName + (session.spec.options?.summary.map { " · " + $0 } ?? "")]
        if let badge = session.cloudBadge { lines.append(session.cloudMoveStep ?? badge.label) }
        if let issue = session.cloudMoveIssue { lines.append(issue.message) }
        if let model = session.modelInUse { lines.append("Now on: " + model) }
        if let branch = session.git?.branch { lines.append("Branch: " + branch) }
        let tasks = session.tasks
        if tasks.total > 0 { lines.append("Tasks: \(tasks.done)/\(tasks.total)" + (tasks.current.map { " · " + $0 } ?? "")) }
        if let evidence = session.testEvidence { lines.append(evidence.passed ? "Tests pass" : "Tests fail") }
        if let cost = session.usage.costUSD, cost > 0 { lines.append(String(format: "Cost: $%.2f", cost)) }
        return lines.joined(separator: "\n")
    }
}

/// An agent that stopped before reaching its prompt: why, its last words, and Restart.
private struct StartupExitCard: View {
    @ObservedObject var session: TerminalSession
    let reason: String
    let restart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text("Exited: " + reason).font(Typeface.callout).foregroundStyle(Palette.failed).lineLimit(2)
            let tail = lastLines
            if !tail.isEmpty {
                Text(tail.joined(separator: "\n"))
                    .font(Typeface.codeSmall)
                    .foregroundStyle(Tone.faint)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(tail.joined(separator: "\n"))
            }
            Button("Restart", action: restart)
                .buttonStyle(.secondaryAction)
                .help("Start the agent again in this terminal (⌘R)")
        }
        .accessibilityElement(children: .contain)
    }

    /// The screen's last few lines: usually the error that stopped it. Read only while this card
    /// shows, which is only for an agent that exited during startup.
    private var lastLines: [String] {
        Array(session.surface.readViewport().split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(3))
    }
}

/// "Working 4m", "Needs you", "Done 12m": state in words, colored only when it matters.
struct StateLabel: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        // Only the clock ticks; the rest of the row re-renders when the session changes.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            // The glyph says the state by shape, the words by name; color is the third cue, not the only one.
            HStack(spacing: Space.xs) {
                StateGlyph(state: session.state, done: isDone, asleep: session.isAsleep)
                Text(text(now: context.date))
                    .font(Typeface.caption.weight(session.state.needsAttention ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
            .fixedSize()
        }
    }

    private var isDone: Bool { session.state == .idle && session.statusWord == "Done" }

    private func text(now: Date) -> String {
        let since = elapsed(since: session.stateChangedAt, now: now)
        switch session.state {
        case .working: return "Working \(since)"
        case .needsInput: return "Needs you"
        case .idle: return "\(session.statusWord) · \(since)"
        default: return session.statusWord
        }
    }

    private var color: Color {
        switch session.state {
        case .working, .starting: return Palette.working
        case .needsInput: return Palette.attention
        case .failed: return Palette.failed
        case .idle where isDone && (session.unread || session.finishedUnseen): return Palette.running
        default: return Tone.faint
        }
    }
}

/// A muted "▸ 2 helpers" with a live spinner; opened, a rail hangs off the avatar's column with
/// one tick and one leaf per helper.
private struct HelpersLine: View {
    @ObservedObject var session: TerminalSession
    @State private var open = false

    var body: some View {
        let helpers = session.helpers
        if !helpers.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button { open.toggle() } label: {
                    HStack(spacing: Space.xs + 1) {
                        Text("\(open ? "▾" : "▸") \(helpers.count) helper\(helpers.count == 1 ? "" : "s")")
                        BrailleSpinner()
                    }
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(1)
                }
                .buttonStyle(.plain)
                .padding(.leading, Size.avatar + Space.s)
                .help(summary(helpers))
                .accessibilityLabel("\(helpers.count) helper\(helpers.count == 1 ? "" : "s"), \(open ? "shown" : "hidden")")
                if open {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(helpers.enumerated()), id: \.element.id) { index, helper in
                                HStack(spacing: Space.xs + 1) {
                                    HelperRail(last: index == helpers.count - 1)
                                        .stroke(Tone.hairline, lineWidth: Size.hairline)
                                        .frame(width: Size.avatar + Space.s - Space.xs)
                                    BrailleSpinner()
                                    Text(helper.type).lineLimit(1).truncationMode(.tail)
                                    Spacer(minLength: Space.xs)
                                    Text(elapsed(since: helper.startedAt, now: context.date)).monospacedDigit()
                                }
                                .font(Typeface.caption)
                                .foregroundStyle(Tone.muted)
                                .padding(.vertical, 2)
                                .padding(.leading, Space.xs)
                            }
                        }
                    }
                }
            }
        }
    }

    /// "general-purpose ×2, Explore", for the tooltip.
    private func summary(_ helpers: [Helper]) -> String {
        var counts: [(type: String, n: Int)] = []
        for helper in helpers {
            if let i = counts.firstIndex(where: { $0.type == helper.type }) { counts[i].n += 1 } else { counts.append((helper.type, 1)) }
        }
        return counts.map { $0.n > 1 ? "\($0.type) ×\($0.n)" : $0.type }.joined(separator: ", ")
    }
}

/// One leaf's piece of the rail: the vertical line down the avatar's column (stopping at the tick
/// on the last leaf) and a short horizontal tick to the leaf.
private struct HelperRail: Shape {
    let last: Bool

    func path(in rect: CGRect) -> Path {
        let x = Size.avatar / 2 - Space.xs, mid = rect.midY
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: last ? mid : rect.maxY))
        path.move(to: CGPoint(x: x, y: mid))
        path.addLine(to: CGPoint(x: rect.maxX - Space.xs, y: mid))
        return path
    }
}

/// What an agent is blocked on, with the answer right there. A plan in plan mode is shown as a
/// plan, with approving it as the primary action.
private struct ApprovalStrip: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    let error: String?
    let answer: (PromptAnswer) -> Void

    private var asksTrust: Bool { session.asksTrust }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let place = session.approvalPlace?.text {
                Text(place)
                    .font(Typeface.micro.monospacedDigit())
                    .foregroundStyle(Palette.attention)
                    .help("This agent has more than one request waiting. The next appears when you answer this one.")
            }
            // A question shows what was asked; only permission requests get Allow / Deny.
            if let question = session.pendingQuestion, session.pendingPlan == nil, !asksTrust {
                QuestionCard(session: session, store: store, question: question)
            } else {
                // The row speaks the request and carries these buttons as its own named actions.
                permissionCard.accessibilityHidden(true)
            }
        }
    }

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let plan = session.pendingPlan {
                Text(planTitle(plan))
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.text)
                    .lineLimit(2)
                ShowMoreButton(title: "Read the plan (\(lineCount(plan)))") { actions.showPlan(session) }
            } else if let request = session.pendingDetail {
                RequestText(request: request, open: Binding(
                    get: { session.openedRequest?.id == request.id },
                    set: { session.openedRequest = $0 ? OpenedRequest(id: request.id) : nil }))
            } else {
                Text(session.pendingRequest ?? session.state.detail ?? "Waiting for you")
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
                // Read off the agent's screen or its notice, which can say less than it is asking.
                if !TerminalSession.isUsersOwn(session.state.detail ?? "") {
                    ShowMoreButton(title: "Only the terminal shows the whole request") { store.select(session) }
                }
            }
            HStack(spacing: Space.xs) {
                Button(session.pendingPlan != nil ? "Approve Plan" : asksTrust ? "Trust Folder" : "Allow") { answer(.approve) }
                    .buttonStyle(.primaryAction)
                    .help(session.pendingPlan != nil ? "Approve the plan and let the agent start (⌥⌘Y)" : "Allow once (⌥⌘Y)")
                Button(session.pendingPlan != nil ? "Keep Planning" : "Deny") { answer(.deny) }
                    .buttonStyle(.secondaryAction)
                    .help("⌥⌘N")
                Spacer(minLength: 0)
                Menu {
                    if session.pendingPlan != nil {
                        Button("Read the Plan") { actions.showPlan(session) }
                    } else {
                        Button(store.alwaysRuleText(for: session).map { "Always Allow \($0)" } ?? "Always Allow (Claude's Suggested Scope)") { answer(.always) }
                    }
                    Button("Show Terminal") { store.select(session) }
                } label: {
                    Image(systemName: "ellipsis").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
                }
                .tint(Tone.muted)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More")
                .accessibilityLabel("More answers")
            }
            if let opened = session.openedRequest, opened.byAllow != nil, opened.id == session.pendingDetail?.id {
                Text(SessionStore.readFirst).font(Typeface.caption).foregroundStyle(Palette.attention)
            }
            if let error {
                Text(error).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
    }

    private func planTitle(_ plan: String) -> String {
        let firstLine = plan.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let title = firstLine.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces)) } ?? "Plan"
        return "Plan ready: " + title
    }

    private func lineCount(_ text: String) -> String {
        let count = text.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(count) line\(count == 1 ? "" : "s")"
    }
}

/// What the agent actually asked (AskUserQuestion): the question, its real options as numbered rows
/// that answer in the terminal on click, and a way into the terminal for anything else. Several
/// questions, multi-select, or an unreadable payload offer "Answer in terminal" / "Open terminal"
/// instead, since only a single-select list is driven reliably by keystrokes.
private struct QuestionCard: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let question: PendingQuestion
    @State private var expanded = false
    @State private var error: String?

    /// More options than this scroll inside a fixed height rather than growing the row.
    private static let visibleOptions = 4
    private static let listHeight: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(label).font(Typeface.micro).foregroundStyle(Palette.attention)
            switch question.mode {
            case .unavailable:
                Text(session.state.detail ?? "Waiting for you").font(Typeface.callout).foregroundStyle(Tone.muted)
                terminalButton("Open terminal")
            case .terminalOnly:
                questionText(question.items[0].question)
                terminalButton("Answer in terminal")
            case .options:
                let item = question.items[0]
                questionText(item.question)
                if item.options.count > Self.visibleOptions {
                    ScrollView { optionList(item) }
                        .scrollIndicators(.automatic)
                        .frame(height: Self.listHeight)
                } else {
                    optionList(item)
                }
            }
            if let error {
                Text(error).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
    }

    private var label: String {
        question.items.count > 1 ? "Question · \(question.items.count) questions" : "Question"
    }

    /// Three lines, then tap to read the rest.
    private func questionText(_ text: String) -> some View {
        Text(text)
            .font(Typeface.callout)
            .foregroundStyle(Tone.text)
            .lineLimit(expanded ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
            .onTapGesture { expanded.toggle() }
            .help(expanded ? "" : text)
    }

    private func optionList(_ item: PendingQuestion.Item) -> some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            ForEach(Array(item.options.enumerated()), id: \.offset) { index, option in
                QuestionOptionRow(number: index + 1, title: option.label, detail: option.description) { choose(index) }
            }
            QuestionOptionRow(number: nil, title: "Type something…", detail: nil, muted: true) { store.select(session) }
        }
    }

    private func terminalButton(_ title: String) -> some View {
        Button(title) { store.select(session) }
            .buttonStyle(.secondaryAction)
            .help("Show the terminal to answer there")
    }

    private func choose(_ index: Int) {
        store.answerQuestion(session, option: index) { result in
            switch result {
            case .success: error = nil
            case .failure(let failure):
                error = failure.description
                store.select(session)
            }
        }
    }
}

/// One numbered answer: the label on one line (tail-truncated, full text on hover) and, under it,
/// the option's description in at most two lines.
private struct QuestionOptionRow: View {
    let number: Int?
    let title: String
    let detail: String?
    var muted = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(number.map(String.init) ?? "…")
                    .font(Typeface.caption.monospacedDigit())
                    .foregroundStyle(Tone.faint)
                    .frame(minWidth: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(Typeface.callout)
                        .foregroundStyle(muted ? Tone.muted : Tone.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let detail {
                        Text(detail)
                            .font(Typeface.caption)
                            .foregroundStyle(Tone.faint)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.xs + 2)
            .padding(.vertical, Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Tone.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help([title, detail].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// Browsers, servers and shells: one line each.
private struct UtilityRow: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    let actions: SessionActions
    var nested = false

    private var driver: AgentBrowser.Activity? {
        AgentBrowser.shared.activity.flatMap { $0.browser == session.label ? $0 : nil }
    }

    var body: some View {
        HStack(spacing: Space.s) {
            KindMark(kind: session.kind, font: Typeface.body)
                .foregroundStyle(driver == nil ? Tone.muted : Palette.working)
                .frame(width: Size.avatar)
                .accessibilityLabel(session.kind.displayName)
            VStack(alignment: .leading, spacing: 0) {
                Text(session.label).font(Typeface.body).lineLimit(1)
                if session.kind == .browser {
                    Text(driver.map { "@\($0.agent) · \($0.action)" } ?? session.spec.url.map(abbreviateURL) ?? "New tab")
                        .font(Typeface.caption)
                        .foregroundStyle(driver == nil ? Tone.faint : Palette.working)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: Space.xs)
            if let cloudMark = session.cloudMark { CloudMark(text: cloudMark) }
            if session.isMinimized {
                Text("Parked").font(Typeface.micro).foregroundStyle(Tone.faint)
            }
            if session.kind != .browser {
                PortChips(ports: session.ports, boxPorts: session.boxPorts, compact: true)
                StateGlyph(state: session.state)
            }
        }
        .padding(.leading, nested ? Size.avatar + Space.s : 0)
        .modifier(RowChrome(selected: store.selectedID == session.id, press: RowPress(session: session, store: store)))
        .contextMenu { SessionMenu(session: session, actions: actions) }
        .opacity(session.isMinimized ? 0.6 : 1)
        .help(session.foregroundProcess ?? session.spec.command ?? session.spec.url ?? abbreviateHome(session.spec.cwd))
    }
}

private struct ClosedRow: View {
    let spec: LaunchSpec
    let reopen: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            AgentAvatar(kind: spec.kind, dimmed: true)
            VStack(alignment: .leading, spacing: 0) {
                Text(spec.label).font(Typeface.body).foregroundStyle(Tone.muted).lineLimit(1)
                if let summary = spec.summary ?? spec.memory?.task {
                    Text(summary).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1)
                }
            }
            Spacer(minLength: Space.xs)
            Text("Reopen").font(Typeface.caption.weight(.medium)).foregroundStyle(Palette.accent)
        }
        .modifier(RowChrome(selected: false, press: RowPress(other: reopen)))
        .help(spec.canResume ? "Reopen @\(spec.label) and resume its conversation"
                             : "Reopen @\(spec.label) as a new conversation in its folder")
    }
}

// MARK: - Top bar

/// The sidebar's top inset: room for the traffic lights, the sidebar toggle beside them, and
/// somewhere to drag the window by.
private struct SidebarTopBar: View {
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            IconButton(symbol: "sidebar.left", help: "Hide the sidebar (⌃⌘S)", action: toggle)
            Spacer(minLength: 0)
        }
        .padding(.leading, Size.trafficLights)
        .frame(height: Size.titlebar)
        .background(WindowDragArea())
    }
}

// MARK: - Composer

/// What the composer shows of the store.
private struct ComposerPlace: Equatable {
    let launching: Bool
    /// The selected terminal's project.
    let selected: String?
    let folders: [String]

    @MainActor init(_ store: SessionStore) {
        launching = store.launchingCount > 0
        selected = store.selected.map { $0.git?.mainRoot ?? $0.spec.cwd }
        let roots = store.sessions.map { $0.git?.mainRoot ?? $0.spec.cwd }
        folders = Array(NSOrderedSet(array: roots).array as? [String] ?? [])
    }
}

/// Types a task straight to new agents, no sumi in between. Several agents on one task race,
/// each in its own worktree. Given what it shows rather than the store, which changes many times a
/// second while agents work: its menus are costly to rebuild.
private struct Composer: View, Equatable {
    let place: ComposerPlace
    let actions: SessionActions
    @State private var text = ""
    @State private var agents = ComposerAgents()
    @State private var mode: PermissionMode? = AppSettings.defaultMode
    @StateObject private var models = ModelPicker()
    @State private var folder: String?
    @FocusState private var focused: Bool

    private var targetFolder: String {
        folder ?? place.selected ?? NSHomeDirectory()
    }

    /// `actions` are the window's, the same for its whole life.
    nonisolated static func == (a: Composer, b: Composer) -> Bool { a.place == b.place }

    private var kinds: [SessionKind] { agents.kinds }

    private var canSend: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !kinds.isEmpty }

    var body: some View {
        let _ = SidebarRenderCounter.chrome += 1
        VStack(alignment: .leading, spacing: Space.s) {
            TextField(place.launching ? "Starting…" : "Ask a new agent…", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Typeface.body)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(submit)
                .accessibilityLabel("Task for a new agent")
            HStack(spacing: Space.xs) {
                Menu {
                    Button("Claude Code") { agents = ComposerAgents() }
                    Button("Codex") { agents = ComposerAgents(claude: 0, codex: 1) }
                    Button("Antigravity") { agents = ComposerAgents(claude: 0, agy: 1) }
                    Button("Claude and Codex, Side by Side") { agents = ComposerAgents(codex: 1) }
                    Divider()
                    countPicker("Claude Agents", $agents.claude)
                    countPicker("Codex Agents", $agents.codex)
                    countPicker("Antigravity Agents", $agents.agy)
                } label: {
                    Text(agents.title).foregroundStyle(kinds.count == 1 ? kinds[0].tint : Tone.text)
                }
                .tint(kinds.count == 1 ? kinds[0].tint : Tone.text)
                .fixedSize()
                .help("Which agents take the task. Several agents each get their own worktree.")
                Menu {
                    Picker("Permissions", selection: $mode) {
                        Text("As Configured").tag(PermissionMode?.none)
                        ForEach(PermissionMode.allCases) { Label($0.title, systemImage: $0.symbol).tag(PermissionMode?.some($0)) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: mode?.symbol ?? "hand.raised")
                        .foregroundStyle(mode == nil ? Tone.faint : Tone.text)
                }
                .tint(mode == nil ? Tone.faint : Tone.text)
                .fixedSize()
                .help(mode.map { "\($0.title): \($0.detail)" } ?? "Permissions: as configured in the agent")
                .accessibilityLabel("Permissions: " + (mode?.title ?? "as configured"))
                if !kinds.isEmpty { ModelMenu(picker: models, kinds: modelKinds) }
                Menu {
                    ForEach(place.folders, id: \.self) { dir in Button(abbreviateHome(dir)) { folder = dir } }
                    if !place.folders.isEmpty { Divider() }
                    Button("Choose Folder…") { chooseFolder() }
                } label: {
                    Text(URL(fileURLWithPath: targetFolder).lastPathComponent)
                        .foregroundStyle(Tone.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .tint(Tone.muted)
                .fixedSize()
                .help("Project: " + abbreviateHome(targetFolder))
                Spacer(minLength: 0)
                if place.launching { ProgressView().controlSize(.mini) }
                Button(action: submit) {
                    Image(systemName: "arrow.up")
                        .font(Typeface.caption.weight(.bold))
                        .foregroundStyle(canSend ? Tone.floor : Tone.faint)
                        .frame(width: Size.iconButton, height: Size.iconButton)
                        .background(canSend ? Palette.accent : Tone.raised, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Start (Return)")
                .accessibilityLabel("Start agent")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .font(Typeface.caption.weight(.medium))
        }
        .padding(Space.m)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.pane, style: .continuous)
            .strokeBorder(focused ? Tone.focus : Color.clear))
        .acceptsAttachments($text)
        .help("Drop files or images to attach them")
        .task(id: ModelPicker.Place(folder: targetFolder, kinds: modelKinds)) {
            await models.load(ModelPicker.Place(folder: targetFolder, kinds: modelKinds))
        }
    }

    /// Each CLI once, however many agents of it take the task.
    private var modelKinds: [SessionKind] { SessionKind.allCases.filter(kinds.contains) }

    private func submit() {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !kinds.isEmpty else { return }
        let sent = text
        text = ""
        let chosen = Dictionary(uniqueKeysWithValues: modelKinds.map { ($0, models.choice($0)) })
        models.used(for: modelKinds, in: targetFolder)
        actions.dispatch(task, kinds, targetFolder, mode.map { AgentOptions(mode: $0) }, chosen) { started in
            // Nothing took the task, so it goes back, in front of anything typed since.
            if !started { text = text.isEmpty ? sent : sent + "\n" + text }
        }
    }

    private func countPicker(_ title: String, _ count: Binding<Int>) -> some View {
        Picker(title, selection: count) {
            ForEach(0...4, id: \.self) { Text($0 == 0 ? "None" : "\($0)").tag($0) }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: expandTilde(targetFolder))
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }
}

// MARK: - Footer

/// What the footer shows of the store.
private struct FooterFacts: Equatable {
    struct Meter: Equatable {
        let name: String
        let limits: RateLimits
    }

    let layout: LayoutMode
    let phoneMode: Bool
    let waitingCount: Int
    /// Who is waiting, longest first.
    let waiting: [String]
    let meters: [Meter]
    /// The room Sumi's mark takes on this screen.
    let markSize: CGFloat

    @MainActor init(_ store: SessionStore) {
        layout = store.layout
        phoneMode = store.phoneModeAvailable || store.isPhoneModeOn
        waitingCount = store.attentionCount
        waiting = waitingCount > 0 ? store.waitingSessions.map(\.label) : []
        meters = store.usageMeters.map { Meter(name: $0.name, limits: $0.limits) }
        markSize = SumiDock.markSize(for: NSScreen.main) + Space.s
    }
}

/// Given what it shows rather than the store, for the reason the composer is.
private struct SidebarFooter: View, Equatable {
    let facts: FooterFacts
    let store: SessionStore
    let actions: SessionActions

    /// The store and `actions` are the window's, the same for its whole life.
    nonisolated static func == (a: SidebarFooter, b: SidebarFooter) -> Bool { a.facts == b.facts }

    var body: some View {
        let _ = SidebarRenderCounter.chrome += 1
        VStack(spacing: Space.s) {
            Hairline()
            WindowControls(facts: facts, store: store, actions: actions)
                .padding(.horizontal, Space.m)
            // The meters stack when several CLIs are in use; each is labeled then. A lone Codex or
            // Antigravity meter is labeled too: an unlabeled one reads as Claude's. The machine
            // button sits at the row's end, where there's room at any sidebar width.
            HStack(alignment: .center, spacing: Space.s) {
                VStack(alignment: .leading, spacing: Space.s) {
                    let meters = facts.meters
                    ForEach(meters, id: \.name) { meter in
                        UsageMeter(limits: meter.limits, label: meters.count > 1 || meter.name != "Claude" ? meter.name : nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Here rather than in the controls above, which already fill a narrow sidebar.
                MachineButton(steward: .shared, store: store)
            }
            // Sumi's mark floats in this corner (SumiDock), so the row starts past it
            // and is as tall as its button.
            .frame(minHeight: facts.markSize)
            .padding(.leading, Space.m + facts.markSize + Space.s)
            .padding(.trailing, Space.m)
            .padding(.bottom, Space.m)
        }
    }
}

/// The window's actions (there is no toolbar): search, run, editor, layout, inspector, and new.
/// Every one also has its menu item and shortcut.
private struct WindowControls: View {
    let facts: FooterFacts
    let store: SessionStore
    let actions: SessionActions
    /// Looked up when the controls appear, not as a default, which is worked out again every time
    /// they are drawn: finding installed editors asks Launch Services about each.
    @State private var editorName: String?

    var body: some View {
        HStack(spacing: Space.xs) {
            IconButton(symbol: "magnifyingglass", help: "Go to a terminal or run a command (⌘P)") {
                NSApp.sendAction(#selector(AppDelegate.showSwitcher(_:)), to: nil, from: nil)
            }
            IconButton(symbol: "play", help: "Run a project action: tests, dev server, build", action: actions.showProjectActions)
            IconButton(symbol: "chevron.left.forwardslash.chevron.right", help: "Open in \(editorName ?? "your editor") (⌥⌘O)") {
                NSApp.sendAction(#selector(AppDelegate.openInEditor(_:)), to: nil, from: nil)
            }
            LayoutPicker(selection: facts.layout, choose: store.setLayout)
            IconButton(symbol: "sidebar.right", help: "Show or hide the inspector (⌥⌘I)", action: actions.toggleInspector)
            if facts.phoneMode { PhoneModeButton(store: store) }
            Spacer(minLength: Space.xs)
            if facts.waitingCount > 0 {
                WaitingBadge(count: facts.waitingCount, labels: facts.waiting, store: store,
                             action: store.selectNextNeedingAttention)
            }
            Menu {
                Button("New Terminal…", action: actions.newSession)
                Divider()
                ForEach(SessionKind.allCases) { kind in
                    Button { NSApp.sendAction(#selector(AppDelegate.newSessionOfKind(_:)), to: nil, from: KindSender(kind: kind)) } label: {
                        Label("New \(kind.displayName)", systemImage: kind.symbol)
                    }
                }
            } label: {
                // The same face as the IconButtons beside it.
                Image(systemName: "plus").font(Typeface.caption.weight(.semibold)).foregroundStyle(Tone.muted)
                    .frame(width: Size.iconButton, height: Size.iconButton)
            } primaryAction: {
                actions.newSession()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("New terminal (⌘N)")
            .accessibilityLabel("New terminal")
        }
        .frame(height: Size.iconButton)
        .onAppear { editorName = Editors.preferred?.name }
    }
}

/// Focus, split, grid: three small icons in one pill.
private struct LayoutPicker: View {
    let selection: LayoutMode
    let choose: (LayoutMode) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(LayoutMode.allCases.enumerated()), id: \.element) { index, mode in
                let selected = mode == selection
                Button { choose(mode) } label: {
                    Image(systemName: mode.symbol)
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(selected ? Tone.text : Tone.muted)
                        .frame(width: Size.iconButton, height: Size.iconButton - Space.xs)
                        .background(selected ? Tone.raised : .clear, in: RoundedRectangle(cornerRadius: Radius.control - 1, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(mode.title) (⌥⌘\(index + 1))")
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(Space.xxs)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.control + 1, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal layout")
    }
}

/// Messages other agents sent that haven't reached this one yet: it is mid-turn or blocked.
/// Gold once a sender has been told its message is stale.
private struct QueuedTag: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        let summary = session.queueSummary
        Tag(text: "\(summary.count) queued", tint: summary.stale ? Palette.attention : Tone.muted)
            .help(help)
            .accessibilityLabel("\(summary.count) message\(summary.count == 1 ? "" : "s") queued, not delivered yet")
    }

    private var help: String {
        let lines = session.queue.prefix(6).map { message in
            let from = message.sender.map { "@" + $0 } ?? "you"
            return "• \(message.id) from \(from), \(elapsed(since: message.queuedAt)) ago: " + String(message.text.prefix(80))
        }
        return (["Not delivered yet. They land when @\(session.label) is free; senders hear when they do."] + lines)
            .joined(separator: "\n")
    }
}

/// Shown only while sessions need you. A click still takes you to the one that has waited
/// longest, as it always has; ⌥-click opens standup, every agent with what needs you first.
private struct WaitingBadge: View {
    let count: Int
    /// Who is waiting, longest first: the coalesced banner's names, kept on screen.
    var labels: [String] = []
    let store: SessionStore
    let action: () -> Void
    @State private var showsStandup = false

    private var who: String {
        guard !labels.isEmpty else { return "" }
        let named = labels.prefix(4).map { "@" + $0 }.joined(separator: ", ")
        return "\n" + named + (labels.count > 4 ? " and \(labels.count - 4) more" : "")
    }

    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.option) { showsStandup.toggle() } else { action() }
        } label: {
            HStack(spacing: Space.xs) {
                StateGlyph(state: .needsInput(""))
                Text(String(count)).monospacedDigit()
            }
            .font(Typeface.caption.weight(.semibold))
            .foregroundStyle(Palette.attention)
            .padding(.horizontal, Space.s)
            .frame(height: Size.iconButton)
            .background(Palette.attention.opacity(0.12), in: Capsule())
            // A narrow sidebar used to squeeze the count out, leaving a bare dot.
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help((count == 1 ? "1 needs you" : "\(count) need you") + " · go to the one that has waited longest (⌘J); ⌥-click for standup (⌥⌘J)" + who)
        .accessibilityLabel(count == 1 ? "1 agent needs you" : "\(count) agents need you")
        .accessibilityHint("Goes to the agent that has waited longest")
        .popover(isPresented: $showsStandup, arrowEdge: .top) {
            StandupView(store: store) { showsStandup = false }
        }
    }
}

/// What the hidden sidebar leaves on the canvas: the button to bring it back and, when anything
/// is waiting, the worded "N needs you" pill, so the waiting count never disappears with it.
struct CanvasBandControls: View {
    @ObservedObject var store: SessionStore
    let showSidebar: () -> Void

    var body: some View {
        HStack(spacing: Space.s) {
            IconButton(symbol: "sidebar.left", help: "Show the sidebar (⌃⌘S)", action: showSidebar)
            let waiting = store.attentionCount
            if waiting > 0 {
                Button(action: store.selectNextNeedingAttention) {
                    HStack(spacing: Space.xs + 2) {
                        StateGlyph(state: .needsInput(""))
                        Text(waiting == 1 ? "1 needs you" : "\(waiting) need you")
                        KeyboardHint(keys: "⌘J")
                    }
                    .font(Typeface.callout.weight(.semibold))
                    .foregroundStyle(Palette.attention)
                    .padding(.horizontal, Space.s)
                    .frame(height: Size.iconButton)
                    .background(Palette.attention.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Go to the agent that has waited longest (⌘J)")
                .accessibilityLabel(waiting == 1 ? "1 agent needs you" : "\(waiting) agents need you")
            }
        }
        .fixedSize()
    }
}

/// Account usage windows shared by every agent: the thing that actually caps parallelism. Always
/// with the reading's age, since it only moves when an agent on that account takes a turn.
struct UsageMeter: View {
    let limits: RateLimits
    var label: String?

    /// Wide enough for "Week" and "100%" in the micro face, so the bars line up.
    private static let titleWidth: CGFloat = 30
    private static let percentWidth: CGFloat = 32

    var body: some View {
        TimelineView(.everyMinute) { time in
            // The timeline's date is the start of the minute, which a reading may be newer than.
            let now = max(time.date, limits.readAt ?? time.date)
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    if let label { Text(label).fontWeight(.medium).foregroundStyle(Tone.muted) }
                    Text(limits.age(now: now)).foregroundStyle(Tone.faint)
                }
                .font(Typeface.micro)
                .lineLimit(1)
                Group {
                    gauge("5h", limits.fiveHourPercent, limits.fiveHourResets, now: now)
                    gauge("Week", limits.sevenDayPercent, limits.sevenDayResets, now: now)
                }
                .opacity(limits.isStale(now: now) ? 0.6 : 1)
            }
        }
    }

    @ViewBuilder private func gauge(_ title: String, _ percent: Double?, _ reset: Date?, now: Date) -> some View {
        if let percent {
            // Reset since it was read: what has been used after that isn't known, so not "0%".
            let isReset = reset.map { $0 <= now } ?? false
            let high = percent > 80 && !isReset
            let fraction = isReset ? 0 : max(0, min(percent, 100)) / 100
            HStack(spacing: Space.s) {
                Text(title).foregroundStyle(Tone.faint)
                    .frame(width: Self.titleWidth, alignment: .leading)
                UsageBar(fraction: fraction, high: high)
                Text(isReset ? "reset" : "\(Int(percent))%").monospacedDigit().foregroundStyle(high ? Palette.attention : Tone.faint)
                    .frame(width: Self.percentWidth, alignment: .trailing)
            }
            .font(Typeface.micro)
            .lineLimit(1)
            .help("\(title == "5h" ? "5-hour" : "Weekly") usage"
                  + (reset.map { " · \(isReset ? "reset" : "resets") \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""))
        }
    }
}

/// The thin bar of a usage window.
struct UsageBar: View {
    let fraction: Double
    let high: Bool

    var body: some View {
        Capsule().fill(Tone.raised)
            .frame(height: 3)
            .overlay(alignment: .leading) {
                GeometryReader { bar in
                    Capsule().fill(high ? Palette.attention : Tone.muted)
                        .frame(width: bar.size.width * fraction)
                }
            }
    }
}

// MARK: - Shared pieces

struct PortChips: View {
    let ports: [Int]
    var boxPorts: [BoxPort] = []
    var compact = false

    var body: some View {
        let room = compact ? 2 : 4
        HStack(spacing: Space.xs) {
            ForEach(ports.prefix(room), id: \.self) { port in
                let server = DevServer(port: port)
                Button { server.openOutside() } label: {
                    Tag(text: server.label, tint: Palette.running, mono: true)
                }
                .buttonStyle(.plain)
                .help(server.help)
                .contextMenu {
                    Button("Open in Browser") { server.openOutside() }
                    Button("Open in Tako") {
                        NSApp.sendAction(#selector(AppDelegate.openPreview(_:)), to: nil, from: PortSender(port: port))
                    }
                    if let there = ForwardedPorts.boxPort(port) { Button("Close on This Mac") { there.close() } }
                }
            }
            ForEach(boxPorts.prefix(max(0, room - ports.count)), id: \.self) { BoxPortChip(port: $0) }
        }
    }
}

final class PortSender: NSObject {
    let port: Int
    init(port: Int) { self.port = port }
}

struct SessionMenu: View {
    let session: TerminalSession
    let actions: SessionActions

    var body: some View {
        if session.kind.isAgent {
            Button("Review Changes") { actions.review(session) }
            if session.kind == .claude {
                Button("Fork Conversation") { _ = session.store?.fork(session) }
                    .disabled(session.spec.agentSessionId == nil)
            }
            Button("Change Model…") {
                session.store?.select(session)
                if !session.openModelPicker() { NSSound.beep() }
            }
            .disabled(!session.atRest)
            .help("Opens the agent's own model picker, when its prompt is empty")
            if session.store?.rateLimitReset(for: session) != nil {
                Button("Continue When the Limit Resets") { session.store?.continueAtReset(session) }
            }
            if session.resumeAt != nil {
                Button("Cancel Scheduled Continue") { session.store?.cancelContinue(session) }
            }
            if session.spec.isCloud, let helpers = session.store?.chromeHelpers {
                ChromeHelperMenuItem(session: session, helpers: helpers)
            }
        }
        if session.kind != .browser {
            Button("Open in \(Editors.preferred?.name ?? "Editor")") { Editors.open(session.spec.workPath) }
        }
        if let store = session.store, !store.raceSiblings(of: session).isEmpty {
            Button("Pick This One…") { actions.pickWinner(session) }
        }
        Divider()
        Button(session.isMinimized ? "Restore Tile" : "Minimize Tile") {
            session.store?.setMinimized(session, !session.isMinimized)
        }
        Button("Rename…") { actions.rename(session) }
        if session.kind.isAgent && !session.spec.agentMayRename {
            Button("Let Agent Name It") { actions.releaseLabel(session) }
        }
        Button("Restart") { actions.restart(session) }
        if session.isAsleep {
            Button("Wake") { session.store?.wake(session) }
        } else if session.kind.isAgent, !session.isSumi {
            Button("Sleep") { session.store?.sleep(session) }
                .disabled(session.store?.canSleep(session) != true)
                .help("Quit the agent to free its memory; its next message resumes the conversation")
        }
        if session.kind.isAgent, AccountStore.shared.accounts(for: session.kind).count > 1 {
            Menu("Move to Account") {
                ForEach(AccountStore.shared.accounts(for: session.kind)) { account in
                    let current = (session.spec.account ?? AgentAccount.defaultID) == account.id
                    let email = AccountStore.signedInEmail(account)
                    Button((current ? "✓ " : "") + account.name + (email.map { " · \($0)" } ?? " · not signed in")) {
                        session.store?.requestMove(session, to: account)
                    }
                    .disabled(current || email == nil)
                }
            }
        }
        CloudMoveItems(session: session)
        if session.kind == .claude {
            Button("Continue on Phone…") { session.openRemoteControl() }
        }
        Divider()
        Button("Copy Label") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("@" + session.label, forType: .string)
        }
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.spec.workPath)])
        }
        Divider()
        Button("Close", role: .destructive) { actions.close(session) }
    }
}

/// Window-level actions the views can trigger.
@MainActor
struct SessionActions {
    var newSession: () -> Void
    var rename: (TerminalSession) -> Void
    var releaseLabel: (TerminalSession) -> Void
    var restart: (TerminalSession) -> Void
    var close: (TerminalSession) -> Void
    var review: (TerminalSession) -> Void
    /// Opens the inspector on the agent's pending plan.
    var showPlan: (TerminalSession) -> Void = { _ in }
    /// Keeps one racing agent's work and closes the others, after confirming.
    var pickWinner: (TerminalSession) -> Void = { _ in }
    /// Starts agents on a task from the sidebar composer: (task, kinds, folder, options,
    /// each CLI's model, whether any started).
    var dispatch: (String, [SessionKind], String, AgentOptions?, [SessionKind: ModelChoice],
                   @escaping @MainActor (Bool) -> Void) -> Void = { _, _, _, _, _, _ in }
    /// The sidebar footer's and top bar's window controls.
    var toggleSidebar: () -> Void = {}
    var toggleInspector: () -> Void = {}
    /// Pops up the selected session's project actions under the pointer.
    var showProjectActions: () -> Void = {}
}

/// Wraps children onto new lines like text.
struct FlowLayout: Layout {
    var spacing: CGFloat = Space.s - 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxX, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

enum CloudSessionStatus: Equatable {
    case toCloud, toMac, cloud

    var moving: Bool { self != .cloud }
    var label: String {
        switch self {
        case .toCloud: return "To Cloud"
        case .toMac: return "To Mac"
        case .cloud: return "Cloud"
        }
    }
}

extension TerminalSession {
    var cloudAwareReadout: String {
        let move = cloudMoveStep ?? cloudMoveIssue?.message
        let base = move == nil || state.needsAttention ? spokenReadout : label
        let location = cloudBadge?.label ?? (move == nil ? nil : "On this Mac")
        return [base, location, move].compactMap { $0 }.joined(separator: ", ")
    }

    var cloudBadge: CloudSessionStatus? {
        switch cloudMoveTarget {
        case .toBox: return .toCloud
        case .toMac: return .toMac
        case nil: return spec.isCloud ? .cloud : nil
        }
    }

    var cloudMoveStep: String? {
        if let move = cloudMove { return move.line }
        guard cloudMoveTarget != nil else { return nil }
        return "Checking cloud access and project…"
    }
}

private extension CloudMoveIssue {
    @MainActor func hasLoginPane(in store: SessionStore) -> Bool {
        guard let loginPane, let pane = store.sessions.first(where: { $0.id == loginPane }) else { return false }
        if case .exited = pane.state { return false }
        return true
    }

    @MainActor func signInAction(for session: TerminalSession, in store: SessionStore) -> String? {
        guard !signedIn, !connecting, !store.isPhoneModeOn, !session.spec.isCloud, let login,
              login.kind == session.kind, login.account == (session.spec.account ?? AgentAccount.defaultID) else { return nil }
        if hasLoginPane(in: store) { return "Show Sign-In" }
        return "Sign In to " + login.kind.displayName
    }
}

private struct CloudMoveNotice: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var store: SessionStore
    let issue: CloudMoveIssue
    @ObservedObject private var cloud = CloudAvailability.shared

    private var tint: Color {
        if issue.connecting { return Palette.working }
        if issue.signedIn { return Palette.running }
        return issue.login == nil ? Palette.failed : Palette.attention
    }

    private var title: String {
        if issue.connecting { return "Connecting…" }
        if issue.signedIn { return "Signed in" }
        if issue.login != nil { return "Sign-in needed" }
        return "Move stopped"
    }

    private var detail: String {
        if issue.connecting { return "Opening sign-in on the cloud box…" }
        if issue.signedIn { return "Retry the move to continue this session in the cloud." }
        guard let login = issue.login, issue.signInAction(for: session, in: store) != nil else { return issue.message }
        let account = login.account == AgentAccount.defaultID ? "" : " as “\(login.account)”"
        let place = issue.project.map { "\($0.name) · Box \($0.box)" } ?? "this cloud box"
        if issue.hasLoginPane(in: store) {
            return "Finish signing in to \(login.kind.displayName)\(account) in the open pane, then retry here."
        }
        return "Sign in\(account) on \(place), then retry. The box keeps this login."
    }

    private var canRetry: Bool {
        SessionStore.canOfferMove(session, toCloud: !session.spec.isCloud, connected: cloud.canMove)
    }

    @ViewBuilder private var buttons: some View {
        let signIn = issue.signInAction(for: session, in: store)
        if let signIn {
            Button(signIn) { store.openMoveLogin(session) }
                .buttonStyle(.primaryAction)
                .help("Open the sign-in pane for this cloud box")
        }
        Button("Retry Move") { store.requestCloudMove(session, toCloud: !session.spec.isCloud) }
            .buttonStyle(PanelButtonStyle(role: signIn == nil ? .primary : .secondary))
            .disabled(!canRetry)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                if issue.connecting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: issue.signedIn ? "checkmark.circle.fill" : (issue.login == nil ? "exclamationmark.triangle.fill" : "key.fill"))
                }
                Text(title).font(Typeface.callout.weight(.semibold))
                Spacer(minLength: 0)
                IconButton(symbol: "xmark", help: "Dismiss move notice") { session.cloudMoveIssue = nil }
            }
            .foregroundStyle(tint)
            Label(session.spec.isCloud ? "Still in the cloud" : "Still on this Mac",
                  systemImage: session.spec.isCloud ? "cloud.fill" : "laptopcomputer")
                .font(Typeface.caption.weight(.medium))
                .foregroundStyle(Tone.text)
            Text(detail).font(Typeface.callout).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !issue.connecting {
                if !cloud.canMove {
                    Text("Reconnect in Settings › Cloud to retry.").font(Typeface.caption).foregroundStyle(Palette.attention)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.xs) { buttons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: Space.xs) { buttons }
                }
                .padding(.top, Space.xs)
            }
        }
        .padding(Space.s)
        .background(Tone.surface, in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.4), lineWidth: Size.hairline).allowsHitTesting(false))
    }
}

struct CloudSessionBadge: View {
    let status: CloudSessionStatus
    var compact = false

    var body: some View {
        HStack(spacing: Space.xs) {
            if status.moving {
                ProgressView().controlSize(.mini).progressViewStyle(.circular)
            } else {
                Image(systemName: "cloud.fill")
            }
            if !compact { Text(status.label) }
        }
        .font(Typeface.caption.weight(.semibold))
        .foregroundStyle(Palette.working)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Palette.working.opacity(0.12), in: Capsule())
        .fixedSize()
        .layoutPriority(2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.label)
        .help(status.moving ? "Moving " + status.label.lowercased() : "This session is on a cloud box")
    }
}
