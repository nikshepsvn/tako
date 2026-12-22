import AppKit
import Combine
import SwiftUI

/// Claude Code and Codex accounts: who each is signed in as, which one new agents use, and
/// adding or signing in another.
struct AccountsView: View {
    @ObservedObject var accounts: AccountStore
    let signIn: (AgentAccount) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Accounts").font(Typeface.title)
                Text("Each account signs in separately and keeps its own history. Agents stay on the account they started with; you move one from its card or menu when it hits a limit. Add only accounts that are yours: your provider's terms apply to each.")
                    .font(Typeface.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AccountSection(kind: .claude, accounts: accounts, signIn: signIn)
            AccountSection(kind: .codex, accounts: accounts, signIn: signIn)
        }
        .padding(24)
        .frame(width: 560)
        .background(Tone.floor)
    }
}

private struct AccountSection: View {
    let kind: SessionKind
    @ObservedObject var accounts: AccountStore
    let signIn: (AgentAccount) -> Void
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(kind.displayName)
            VStack(spacing: 0) {
                ForEach(accounts.accounts(for: kind)) { account in
                    AccountRow(account: account, isPreferred: accounts.preferredID(for: kind) == account.id,
                               makePreferred: { accounts.setPreferred(account) },
                               signIn: { signIn(account) },
                               remove: account.isDefault ? nil : { accounts.remove(account) })
                    Divider().opacity(0.5)
                }
                HStack(spacing: 8) {
                    TextField("Add an account (e.g. work)", text: $newName)
                        .textFieldStyle(.plain)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Tone.hairline))
        }
    }

    private func add() {
        guard let account = accounts.add(kind: kind, name: newName) else { NSSound.beep(); return }
        newName = ""
        signIn(account)
    }
}

/// What agents moved to this account may bring from the others. Off until turned on: a client's
/// notes or a server's key may be in either.
private struct AccountTakes: View {
    let account: AgentAccount
    @State private var memory = false
    @State private var servers = false

    var body: some View {
        HStack(spacing: Space.m) {
            Text("Also bring here")
            Toggle("Project memory", isOn: $memory)
                .help("Copies a moved agent's project memory notes, only those this account doesn't have")
                .onChange(of: memory) { AccountSharing.set(memory, .memory, for: account) }
            if !account.isDefault {
                Toggle("My MCP servers", isOn: $servers)
                    .help("Agents on this account also get the local MCP servers set up in the default account, with their keys")
                    .onChange(of: servers) { AccountSharing.set(servers, .mcpServers, for: account) }
            }
        }
        .toggleStyle(.checkbox)
        .font(Typeface.caption)
        .foregroundStyle(Tone.muted)
        .onAppear {
            memory = AccountSharing.isOn(.memory, for: account)
            servers = AccountSharing.isOn(.mcpServers, for: account)
        }
    }
}

private struct AccountRow: View {
    let account: AgentAccount
    @ObservedObject private var accounts = AccountStore.shared
    let isPreferred: Bool
    let makePreferred: () -> Void
    let signIn: () -> Void
    let remove: (() -> Void)?

    @State private var email: String?
    @State private var limits: RateLimits?

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.name).font(Typeface.headline)
                    if isPreferred {
                        Text("New agents")
                            .font(Typeface.micro)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Palette.working.opacity(0.16)))
                            .foregroundStyle(Palette.working)
                    }
                }
                Text(email ?? "Not signed in")
                    .font(Typeface.callout)
                    .foregroundStyle(email == nil ? Palette.attention : Color.secondary)
                // Known once an agent on this account has finished a turn.
                if let limits {
                    UsageMeter(limits: limits)
                }
                if let ending = SignInCheck.warning(endsAt: accounts.signInEnds[account.key]) {
                    Text(ending + ". Sign in again before agents on it stop.")
                        .font(Typeface.callout)
                        .foregroundStyle(Palette.attention)
                }
                if account.kind == .claude, accounts.accounts(for: .claude).count > 1 { AccountTakes(account: account) }
            }
            Spacer()
            if !isPreferred {
                Button("Use for New Agents", action: makePreferred).buttonStyle(.secondaryAction)
            }
            Button(email == nil ? "Sign In" : "Sign In Again", action: signIn).buttonStyle(.secondaryAction)
            if let remove {
                Button(role: .destructive, action: remove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove from Tako (its folder and sign-in stay on disk)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        // The sign-in changes when a login terminal finishes, which happens in another window:
        // re-read it when a window becomes key instead of polling the file.
        .onAppear { email = AccountStore.signedInEmail(account) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            email = AccountStore.signedInEmail(account)
        }
        .onReceive(limitsPublisher) { limits = $0[account.key] }
    }

    private var limitsPublisher: AnyPublisher<[String: RateLimits], Never> {
        TerminalSessionFactory.store?.$accountLimits.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()
    }
}

/// The Accounts window, and the menu that moves the selected agent to another account.
@MainActor
final class AccountsController: NSObject, NSMenuDelegate {
    static let shared = AccountsController()
    private var window: NSWindow?

    func show(_ pane: SettingsView.Pane = .accounts) {
        guard let store = TerminalSessionFactory.store else { return }
        // A fresh view each time, so it opens on the pane that was asked for.
        let host = NSHostingController(rootView: SettingsView(pane: pane, signIn: { store.signIn($0) }))
        host.sizingOptions = [.preferredContentSize]
        if let window {
            window.contentViewController = host
        } else {
            let window = NSWindow(contentViewController: host)
            window.title = "Settings"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = Ink.floor
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings(_ sender: Any?) { show(.general) }

    /// "Move to Account" lists the selected agent's other accounts.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let store = TerminalSessionFactory.store, let session = store.selected, session.kind.isAgent else {
            menu.addItem(NSMenuItem(title: "Select an agent to move it", action: nil, keyEquivalent: ""))
            return
        }
        let current = session.spec.account ?? AgentAccount.defaultID
        for account in AccountStore.shared.accounts(for: session.kind) {
            let email = AccountStore.signedInEmail(account)
            let item = NSMenuItem(title: account.name + (email.map { " · \($0)" } ?? " · not signed in"),
                                  action: #selector(move(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = account.id
            item.state = account.id == current ? .on : .off
            item.isEnabled = account.id != current && email != nil && !session.spec.isCloud
            menu.addItem(item)
        }
        menu.addItem(.separator())
        if let git = session.git {
            // The current account, for every new agent in this repository; again to clear it.
            let name = AccountStore.shared.given(current, kind: session.kind).name
            let item = NSMenuItem(title: "Use \(name) for New \(session.kind.displayName) Agents in \(git.project)",
                                  action: #selector(useForProject(_:)), keyEquivalent: "")
            item.target = self
            item.state = ProjectAccounts.account(root: git.mainRoot, kind: session.kind) == current ? .on : .off
            menu.addItem(item)
        }
        let manage = NSMenuItem(title: "Accounts…", action: #selector(showAccounts(_:)), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)
    }

    @objc private func move(_ sender: NSMenuItem) {
        guard let store = TerminalSessionFactory.store, let session = store.selected,
              let id = sender.representedObject as? String,
              let account = AccountStore.shared.account(id, kind: session.kind) else { return }
        store.requestMove(session, to: account)
    }

    @objc private func useForProject(_ sender: NSMenuItem) {
        guard let session = TerminalSessionFactory.store?.selected, let root = session.git?.mainRoot else { return }
        ProjectAccounts.set(sender.state == .on ? nil : session.spec.account ?? AgentAccount.defaultID, root: root, kind: session.kind)
    }

    @objc func showAccounts(_ sender: Any?) { show() }
}
