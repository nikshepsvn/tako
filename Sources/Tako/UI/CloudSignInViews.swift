import SwiftUI

/// On the card of a cloud agent whose sign-in is missing or was refused: the one thing that fixes it.
struct CloudSignInButton: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @ObservedObject var signIns: CloudSignIns

    var body: some View {
        let account = AccountStore.shared.given(session.spec.account, kind: session.kind)
        let fix = signIns.fix(for: session.id, kind: session.kind, account: account)
        Button(fix.title) { signIns.perform(fix, for: session, account: account, store: store) }
            .buttonStyle(.secondaryAction)
            .help(fix.help)
    }
}

/// An account and cloud boxes, in Settings › Accounts: whether its sign-in goes there, and the way
/// to start or stop that. Only once cloud is in use, or something was agreed to.
struct CloudSignInRow: View {
    let account: AgentAccount
    @ObservedObject var signIns: CloudSignIns
    @State private var token = ""
    @State private var problem: String?
    @State private var saving = false

    private var isShown: Bool { CloudSettings.anyCloud || signIns.grants[account] != nil || signIns.addingToken == account.key }
    private var status: CloudSignInStatus { signIns.status(account) }
    private var hasToken: Bool { signIns.claudeTokens.contains(account.key) }
    private var isAdding: Bool { signIns.addingToken == account.key }

    var body: some View {
        if isShown {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.s) {
                    Text("Cloud boxes: \(status.title)")
                        .font(Typeface.callout)
                        .foregroundStyle(status.isTrouble ? Palette.attention : Tone.text)
                    Spacer(minLength: Space.m)
                    action
                }
                Text(status.detail).font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
                if isAdding { tokenField }
                if let problem { Text(problem).font(Typeface.caption).foregroundStyle(Palette.failed) }
            }
            .task { await signIns.refresh() }
        }
    }

    @ViewBuilder private var action: some View {
        if account.kind == .claude {
            if isAdding {
                Button("Cancel") { token = ""; problem = nil; signIns.addingToken = nil }.buttonStyle(.secondaryAction)
            } else {
                if signIns.sources.usesClaudeToken {
                    Button(hasToken ? "Replace Token…" : "Add Token…") { signIns.addingToken = account.key }.buttonStyle(.secondaryAction)
                }
                if hasToken { stopButton("Remove Token…") }
            }
        } else if account.kind == .codex {
            if case .shared? = signIns.grants[account] { stopButton("Stop Sharing…") } else {
                Button("Share…") { offer() }.buttonStyle(.secondaryAction)
            }
        }
    }

    private var tokenField: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Text("1. Run claude setup-token and sign in as this account.").fixedSize(horizontal: false, vertical: true)
                Button("Open a Pane") { TerminalSessionFactory.store?.openClaudeTokenPane(for: account) }.buttonStyle(.secondaryAction)
            }
            HStack(spacing: Space.xs) {
                Text("2. Paste the token it prints.")
                SecureField("Claude token for \(account.name)", text: $token, prompt: Text("sk-ant-oat…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(Typeface.code)
                    .onSubmit(save)
                    .accessibilityLabel("Claude token for \(account.name)")
                Button("Save", action: save).buttonStyle(.secondaryAction).disabled(token.isEmpty || saving)
            }
            Text("Saving it lets every cloud agent on this account use it. Code on a box can copy it. Tako can't check whose token it is.")
                .foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
        }
        .font(Typeface.caption)
    }

    private func stopButton(_ title: String) -> some View {
        Button(title) { askToStop() }.buttonStyle(.secondaryAction)
    }

    private func offer() {
        guard let store = TerminalSessionFactory.store else { return }
        Task {
            await signIns.offer(account) { await store.confirmed($0, $1) }
            problem = signIns.grants[account] == nil && !signIns.isAsking(account) ? "There is no Codex sign-in on this Mac to share. Sign in first." : nil
        }
    }

    private func save() {
        let value = CloudSetup.unwrapped(token)
        // An API key would be billed by use, and isn't what this field says it takes.
        guard Vault.isPlainToken(value), !value.hasPrefix("sk-ant-api") else {
            problem = "That isn't a token from claude setup-token. Copy all of it, and nothing else. Nothing was saved."
            return
        }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await signIns.saveClaudeToken(value, for: account)
                (token, problem, signIns.addingToken) = ("", nil, nil)
                signIns.restartRefused(account, sessions: TerminalSessionFactory.store?.sessions ?? [])
            } catch {
                problem = "Not saved: " + BoxText.printable("\(error)").replacingOccurrences(of: value, with: "…")
            }
        }
    }

    private func askToStop() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Stop sending “\(account.name)” to cloud boxes?"
        alert.informativeText = SignInWords.stopping(account, until: signIns.ends(account))
        alert.addButton(withTitle: "Stop").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        presentAlert(alert, in: nil) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { problem = await signIns.stopSharing(account) }
        }
    }
}
