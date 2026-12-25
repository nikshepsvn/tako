import SwiftUI

/// The canvas before anything is running: the mark, one sentence, the ways to start, and on a
/// first run a short checklist until the first agent has started.
struct EmptyStateView: View {
    /// Fixed facts for previews; nil reads them from this Mac.
    var preview: FirstRun.Facts? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @AppStorage(FirstRun.startedKey) private var agentStarted = false
    @State private var signedIn: Set<SessionKind> = []

    private var facts: FirstRun.Facts {
        preview ?? FirstRun.Facts(installed: installed.kinds, signedIn: signedIn, agentStarted: agentStarted)
    }

    var body: some View {
        let firstRun = !FirstRun.isComplete(facts)
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: Space.xl) {
                    VStack(spacing: Space.m) {
                        WaveMark().frame(width: 76, height: 76)
                        Text(firstRun ? "Set up your first agent" : "No agents running").font(Typeface.title)
                        Text(firstRun
                             ? "Three steps, then agents work side by side here, each in its own terminal."
                             : "Start an agent to put it to work, or ask Sumi in the corner to start a few.")
                            .font(Typeface.body)
                            .foregroundStyle(Tone.muted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 420)
                    if firstRun {
                        FirstRunChecklist(facts: facts).frame(maxWidth: 360)
                    }
                    VStack(spacing: Space.xs) {
                        ForEach(SessionKind.allCases) { StartRow(kind: $0) }
                    }
                    .frame(maxWidth: 360)
                    HStack(spacing: Space.l) {
                        shortcut("⌘N", "New terminal")
                        shortcut("⌘P", "Go to…")
                        shortcut("⌘J", "Next waiting")
                    }
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
            .scrollIndicators(.never)
        }
        // No fill of its own: it sits on the canvas, which carries the theme.
        .foregroundStyle(Tone.text)
        .onAppear {
            guard preview == nil, !agentStarted else { return }
            installed.refresh()
            signedIn = Set(FirstRun.agentKinds.filter { kind in
                AccountStore.shared.accounts(for: kind).first.flatMap(AccountStore.signedInEmail) != nil
            })
        }
    }

    private func shortcut(_ keys: String, _ title: String) -> some View {
        HStack(spacing: Space.xs + 2) {
            KeyboardHint(keys: keys)
            Text(title).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize()
        }
    }
}

/// Install, sign in, start: each step with its own action until it is done.
private struct FirstRunChecklist: View {
    let facts: FirstRun.Facts

    var body: some View {
        let steps = FirstRun.steps(facts)
        let current = steps.first { !$0.done }?.id
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                    Image(systemName: step.done ? "checkmark.circle.fill" : "\(index + 1).circle")
                        .font(Typeface.body)
                        .foregroundStyle(step.done ? Palette.running : step.id == current ? Tone.text : Tone.faint)
                        .accessibilityLabel(step.done ? "Done" : "Step \(index + 1)")
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(step.title)
                            .font(Typeface.headline)
                            .foregroundStyle(step.done ? Tone.muted : Tone.text)
                        Text(step.detail)
                            .font(Typeface.caption)
                            .foregroundStyle(Tone.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Space.xs)
                    if step.id == current { action(for: step.id) }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(Space.m)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.pane, style: .continuous))
    }

    @ViewBuilder private func action(for step: FirstRun.StepID) -> some View {
        switch step {
        case .install:
            Menu("Install…") {
                ForEach(FirstRun.agentKinds) { kind in
                    Button(kind.displayName) { if let page = kind.installPage { NSWorkspace.shared.open(page) } }
                }
                Divider()
                Button("Check Again") { InstalledAgents.shared.refresh() }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Opens the agent's install instructions in your browser")
        case .signIn:
            Button("Sign In") { signIn() }
                .buttonStyle(.secondaryAction)
                .help("Opens a terminal running the agent's own sign-in")
        case .start:
            EmptyView()
        }
    }

    /// The first installed agent whose sign-in Tako can see.
    private func signIn() {
        let kind = FirstRun.agentKinds.first { facts.installed?.contains($0) == true && $0.canTellSignIn } ?? .claude
        guard let account = AccountStore.shared.accounts(for: kind).first else { return }
        TerminalSessionFactory.store?.signIn(account)
    }
}

private struct StartRow: View {
    let kind: SessionKind
    @State private var hovering = false

    private var shortcut: String? {
        switch kind {
        case .kumo: return "⇧⌘K"
        case .claude: return "⇧⌘C"
        case .codex: return "⇧⌘X"
        case .agy: return "⇧⌘A"
        case .shell: return "⌘T"
        case .browser: return "⇧⌘B"
        case .server: return nil
        }
    }

    var body: some View {
        Button {
            NSApp.sendAction(#selector(AppDelegate.newSessionOfKind(_:)), to: nil, from: KindSender(kind: kind))
        } label: {
            HStack(spacing: Space.m) {
                AgentAvatar(kind: kind)
                Text(kind.displayName).font(Typeface.body)
                Spacer()
                if let shortcut { KeyboardHint(keys: shortcut) }
            }
            .padding(.horizontal, Space.m)
            .frame(height: 40)
            .background(hovering ? Tone.raised : Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Start \(kind.displayName)")
    }
}

/// The canvas while sessions exist but none is showing on it.
struct NothingOnCanvasView: View {
    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "rectangle.dashed").font(Typeface.title.weight(.light)).foregroundStyle(Tone.faint)
            Text("Nothing on the canvas").font(Typeface.headline).foregroundStyle(Tone.text)
            Text("Your terminals are parked on the shelf, exited, or in their own windows. Pick one in the sidebar to bring it back.")
                .font(Typeface.callout).foregroundStyle(Tone.muted)
                .multilineTextAlignment(.center).frame(maxWidth: 340)
            HStack(spacing: Space.l) {
                hint("⌘P", "Go to…")
                hint("⌘N", "New terminal")
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func hint(_ keys: String, _ title: String) -> some View {
        HStack(spacing: Space.xs + 2) {
            KeyboardHint(keys: keys)
            Text(title).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize()
        }
    }
}

/// Carries a kind through the responder chain from SwiftUI buttons.
final class KindSender: NSObject {
    let kind: SessionKind
    init(kind: SessionKind) { self.kind = kind }
}

@MainActor
enum NSHostingViewFactory {
    static func emptyState() -> NSView {
        let view = NSHostingView(rootView: EmptyStateView())
        view.autoresizingMask = [.width, .height]
        return view
    }

    static func nothingOnCanvas() -> NSView {
        let view = NSHostingView(rootView: NothingOnCanvasView())
        view.autoresizingMask = [.width, .height]
        return view
    }
}
