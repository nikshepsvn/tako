import AppKit
import SwiftUI

/// Settings › Cloud: from nothing to a cloud agent on one screen. Each line says whether what it
/// names is there, and has the one button that fixes it.
struct CloudSettingsView: View {
    @ObservedObject var setup: CloudSetup
    /// Opens the pane where `claude setup-token` runs.
    let connectClaude: () -> Void
    let newCloudAgent: () -> Void

    @State private var boatKey = ""
    @State private var claudeToken = ""
    @State private var github = CloudSettings.sharesGitHub
    @State private var limits = BoxLimits.current

    static let boatKeysPage = URL(string: "https://boat.dev/dashboard?tab=api-keys")!

    private var isReady: Bool { setup.facts?.isReady == true }

    /// Settings grows with its content; on a small screen this pane scrolls instead of leaving it.
    private var tallest: CGFloat { (NSScreen.main?.visibleFrame.height ?? .infinity) - Size.titlebar * 4 }

    var body: some View {
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: tallest)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text(limits.costSentence)
                .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            section("Needed to start a box") {
                row(.boatKey) {
                    if setup.facts?.hasBoatKey == true { removeButton(.boatKey) } else { Link("Get a Key…", destination: Self.boatKeysPage).buttonStyle(.secondaryAction) }
                } field: {
                    if setup.facts?.hasBoatKey == false {
                        secretField("boat API key", text: $boatKey, prompt: "boat_…", action: "Check and Save", busy: setup.isBusy(.boatKey)) {
                            if await setup.saveBoatKey(boatKey) { boatKey = "" }
                        }
                    }
                }
                Hairline()
                row(.sshKey) {
                    if let state = setup.facts?.sshKey, state == .missing || state == .noPublicKey {
                        Button("Make Key") { Task { await setup.makeSSHKey() } }.disabled(setup.isBusy(.sshKey))
                    }
                }
            }
            section("Sign-ins on a box") {
                row(.claude) {
                    if setup.facts?.hasClaudeToken == true, setup.facts?.usesClaudeToken == true { removeButton(.claude) }
                    else if setup.connectingClaude { Button("Cancel") { claudeToken = ""; setup.cancelClaude() } }
                    else if setup.facts?.usesClaudeToken == true { Button("Connect Claude") { setup.connectClaude(openPane: connectClaude) } }
                } field: {
                    if setup.connectingClaude, setup.facts?.hasClaudeToken != true {
                        Text("A pane in Tako's window now runs claude setup-token. Sign in there, copy the token it prints, and paste it here.")
                            .font(Typeface.caption).foregroundStyle(Tone.text).fixedSize(horizontal: false, vertical: true)
                        secretField("Claude token", text: $claudeToken, prompt: "sk-ant-oat…", action: "Save Token", busy: setup.isBusy(.claude)) {
                            if await setup.saveClaudeToken(claudeToken) { claudeToken = "" }
                        }
                    }
                }
                Hairline()
                row(.codex) {}
                Hairline()
                row(.agy) {}
                Hairline()
                githubRow
            }
            section("Limits") {
                LimitField(title: "Dollars a day", detail: spending, prefix: "$", unit: "a day",
                           value: String(format: "%.2f", limits.dailyDollars)) { text in
                    BoxLimitInput.parseDollars(text).map { CloudSettings.dailyDollars = $0; limits = .current }
                }
                Hairline()
                LimitField(title: "Idle minutes", detail: "How long a box waits with no agent working before Tako stops it. Its files are kept.", unit: "min",
                           value: String(limits.idleMinutes)) { text in
                    BoxLimitInput.parseIdleMinutes(text).map { CloudSettings.idleMinutes = $0; limits = .current }
                }
            }
            HStack(spacing: Space.m) {
                Text(isReady ? "Cloud is ready. Nothing has been started." : "No box can start until everything needed is there.")
                    .font(Typeface.callout).foregroundStyle(Tone.muted)
                Spacer(minLength: Space.m)
                Button("Boxes…") { NSApp.sendAction(#selector(AppDelegate.showCloudBoxes(_:)), to: nil, from: nil) }
                Button("New Cloud Agent…", action: newCloudAgent)
                    .buttonStyle(.primaryAction)
                    .disabled(!isReady)
            }
        }
        .buttonStyle(.secondaryAction)
        .padding(Space.xl)
        .task {
            // Money runs on while the screen is open.
            while !Task.isCancelled {
                await look()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        // The Run menu and other windows change the same things.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in Task { await look() } }
    }

    private func look() async {
        github = CloudSettings.sharesGitHub
        limits = .current
        await setup.refresh()
    }

    private var spending: String {
        guard let facts = setup.facts else { return "For all boxes of this Mac together." }
        guard let spent = facts.spentToday else {
            return "Tako can't read its record of today's boxes, so it starts none. Run ht doctor to see which file."
        }
        let running = facts.runningUntil.count
        return "For all boxes of this Mac together. By Tako's own count, about \(CloudSettings.dollars(spent)) is spent today, "
            + (running == 0 ? "with no box running." : "with \(running) box\(running == 1 ? "" : "es") running.")
    }

    private var githubNeed: String? { github ? nil : GitHubAccess.settingsNote(setup.privateProjects) }

    private var githubRow: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Space.m) {
                Text("GitHub").font(Typeface.body)
                if let need = githubNeed { Tag(text: CloudSetupRow.State.missing.word, tint: tint(.missing)).help(need) }
                Spacer(minLength: Space.m)
                Toggle(CloudSettings.githubTitle, isOn: $github)
                    .labelsHidden().toggleStyle(.inkSwitch)
                    .onChange(of: github) { CloudSettings.sharesGitHub = github }
            }
            detail(CloudSettings.githubTitle + ". " + CloudSettings.githubWarning + ".")
            if let need = githubNeed { detail(need, tint: Palette.attention) }
            if setup.facts?.hasGitHubCLI == false {
                detail("GitHub's gh isn't installed on this Mac, so there is no sign-in to send.", tint: github ? Palette.attention : Tone.muted)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    // MARK: - Parts

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader(title)
            VStack(alignment: .leading, spacing: 0) { content() }
                .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Tone.hairline))
        }
    }

    private func row<Action: View, Field: View>(_ item: CloudSetupRow.Item, @ViewBuilder action: () -> Action,
                                               @ViewBuilder field: () -> Field = { EmptyView() }) -> some View {
        let row = setup.row(item)
        return VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Text(row.title).font(Typeface.body)
                // Before the first look nothing is known to be missing.
                if setup.facts != nil { Tag(text: row.state.word, tint: tint(row.state)) }
                Spacer(minLength: Space.m)
                action()
            }
            detail(row.detail)
            field()
            if let notice = setup.notices[item] { detail(notice.text, tint: tint(notice)).textSelection(.enabled) }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    private func detail(_ text: String, tint: Color = Tone.muted) -> some View {
        Text(text).font(Typeface.caption).foregroundStyle(tint).fixedSize(horizontal: false, vertical: true)
    }

    private func tint(_ state: CloudSetupRow.State) -> Color {
        switch state {
        case .done: return Palette.running
        case .missing: return Palette.attention
        case .optional, .onBox: return Tone.muted
        }
    }

    private func tint(_ notice: CloudSetup.Notice) -> Color {
        switch notice {
        case .working: return Tone.muted
        case .good: return Palette.running
        case .warning: return Palette.attention
        case .failed: return Palette.failed
        }
    }

    private func secretField(_ title: String, text: Binding<String>, prompt: String, action: String, busy: Bool,
                             save: @escaping @MainActor () async -> Void) -> some View {
        HStack(spacing: Space.s) {
            SecureField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(Typeface.code)
                .disabled(busy)
                .onSubmit { Task { await save() } }
                .accessibilityLabel(title)
            Button(action) { Task { await save() } }
                .disabled(busy || text.wrappedValue.isEmpty)
        }
        .padding(.top, Space.xs)
    }

    private func removeButton(_ item: CloudSetupRow.Item) -> some View {
        Button("Remove…") { askToRemove(item) }
            .buttonStyle(.destructiveAction)
            .disabled(setup.isBusy(item))
            .accessibilityLabel("Remove \(setup.row(item).title)")
    }

    private func askToRemove(_ item: CloudSetupRow.Item) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = item == .boatKey ? "Remove the boat API key from your Keychain?" : "Remove the Claude token from your Keychain?"
        alert.informativeText = item == .boatKey ? setup.boatKeyRemovalWarning
            : "Claude then asks you to sign in on each new box. Agents already running keep the token until they end, and it stays valid until you revoke it at claude.ai."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        presentAlert(alert, in: nil) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await setup.remove(item) }
        }
    }
}

/// A limit typed in place. What can't be used is refused in words, and the old value stays.
private struct LimitField: View {
    let title: String
    let detail: String
    var prefix = ""
    let unit: String
    let value: String
    let save: (String) -> Result<Void, BoxLimitInput.Refusal>

    @State private var text = ""
    @State private var refusal: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Text(title).font(Typeface.body)
                Spacer(minLength: Space.m)
                if !prefix.isEmpty { Text(prefix).font(Typeface.callout).foregroundStyle(Tone.muted) }
                TextField(title, text: $text)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: Size.titlebar * 2)
                    .focused($focused)
                    .onSubmit(commit)
                    .accessibilityLabel(title)
                Text(unit).font(Typeface.callout).foregroundStyle(Tone.muted)
            }
            Text(detail).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            if let refusal {
                Text("\(refusal) Still \(prefix)\(value) \(unit).").font(Typeface.caption).foregroundStyle(Palette.failed)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .onAppear { text = value }
        .onChange(of: value) { if !focused { text = value } }
        .onChange(of: focused) { if !focused { commit() } }
    }

    private func commit() {
        guard text != value else { refusal = nil; return }
        switch save(text) {
        case .success: refusal = nil
        case .failure(let refused): refusal = refused.message
        }
    }
}

extension SessionStore {
    /// A shell on this Mac: agents can't read it, and neither does Tako. The user copies the token.
    func openClaudeTokenPane(for account: AgentAccount? = nil) {
        var spec = LaunchSpec(label: "claude-token", kind: .shell, cwd: NSHomeDirectory(), command: "claude setup-token")
        spec.labelSource = .auto
        if let account, !account.isDefault { (spec.account, spec.accountKind) = (account.id, account.kind) }
        create(spec)
    }
}
