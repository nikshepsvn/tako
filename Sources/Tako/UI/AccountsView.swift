import AppKit
import Combine
import SwiftUI

/// Every account: who it is signed in as, how much of its limits is left, which one new agents
/// use, and adding or signing in another.
struct AccountsView: View {
    @ObservedObject var accounts: AccountStore
    @ObservedObject var usages: AccountUsages
    let signIn: (AgentAccount) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Accounts").font(Typeface.title)
                    Spacer()
                    Button("Refresh Usage") { usages.refreshAll() }
                        .buttonStyle(.secondaryAction)
                        .disabled(!usages.all.contains { $0.refresh == .ready })
                        .help("Asks each CLI for its own usage report. Uses none of your limits.")
                }
                Text("Each account signs in separately and keeps its own history. Agents stay on the account they started with; you move one from its card or menu when it hits a limit. Add only accounts that are yours: your provider's terms apply to each.")
                    .font(Typeface.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(FirstRun.agentKinds) { kind in
                AccountSection(kind: kind, accounts: accounts, usages: usages, signIn: signIn)
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(Tone.floor)
        .onAppear {
            usages.identifyAll()
            usages.refreshStale()
        }
        // A sign-in finishes in another window: read again who is signed in when one becomes key,
        // instead of polling.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in usages.identifyAll() }
    }
}

private struct AccountSection: View {
    let kind: SessionKind
    @ObservedObject var accounts: AccountStore
    @ObservedObject var usages: AccountUsages
    let signIn: (AgentAccount) -> Void
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(kind.displayName)
            VStack(spacing: 0) {
                ForEach(usages.accounts(kind)) { usage in
                    let account = usage.account
                    AccountRow(usage: usage,
                               makePreferred: { accounts.setPreferred(account) },
                               signIn: { signIn(account) },
                               remove: account.isDefault ? nil : {
                                   accounts.remove(account)
                                   Task {
                                       guard let problem = await CloudSignIns.shared.accountRemoved(account) else { return }
                                       TerminalSessionFactory.store?.report(UserFacingError(headline: "“\(account.name)” was removed from Tako.", detail: problem))
                                   }
                               })
                    if canAdd { Divider().opacity(0.5) }
                }
                if canAdd { addField }
            }
            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Tone.hairline))
        }
    }

    /// agy keeps one sign-in and has no folder to point a second one at.
    private var canAdd: Bool { kind.adapter?.homeVariable.isEmpty == false }

    private var addField: some View {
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
    let usage: AccountUsage
    let makePreferred: () -> Void
    let signIn: () -> Void
    let remove: (() -> Void)?

    private var account: AgentAccount { usage.account }

    private var isSignedIn: Bool { usage.signIn != .signedOut }

    private var identity: String {
        switch usage.signIn {
        case .signedIn(let email): return email
        case .signedOut: return "Not signed in"
        case .unknown(let reason): return reason
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(account.name).font(Typeface.headline)
                        if usage.isPreferred {
                            Text("New agents")
                                .font(Typeface.micro)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Palette.working.opacity(0.16)))
                                .foregroundStyle(Palette.working)
                        }
                    }
                    Text(identity)
                        .font(Typeface.callout)
                        .foregroundStyle(isSignedIn ? Color.secondary : Palette.attention)
                }
                Spacer()
                if !usage.isPreferred {
                    Button("Use for New Agents", action: makePreferred).buttonStyle(.secondaryAction)
                }
                Button(isSignedIn ? "Sign In Again" : "Sign In", action: signIn).buttonStyle(.secondaryAction)
                if let remove {
                    Button(role: .destructive, action: remove) { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove from Tako (its folder and sign-in stay on disk)")
                }
            }
            if isSignedIn { AccountLimits(usage: usage) }
            if let ending = SignInCheck.warning(endsAt: usage.signInEnds) {
                Text(ending + ". Sign in again before agents on it stop.")
                    .font(Typeface.callout)
                    .foregroundStyle(Palette.attention)
            }
            if account.kind == .claude, AccountStore.shared.accounts(for: .claude).count > 1 { AccountTakes(account: account) }
            CloudSignInRow(account: account, signIns: .shared)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

/// An account's limits as `AccountUsage` has them: used, left, when each resets, and how old the
/// reading is.
private struct AccountLimits: View {
    let usage: AccountUsage

    private static let nameWidth: CGFloat = 110
    private static let barWidth: CGFloat = 60

    var body: some View {
        TimelineView(.everyMinute) { time in
            VStack(alignment: .leading, spacing: Space.xxs) {
                ForEach(usage.windows) { row($0, now: time.date) }
                Text(status(now: max(time.date, usage.readAt ?? time.date)))
                    .foregroundStyle(usage.problem == nil ? Tone.faint : Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(Typeface.caption)
        }
    }

    private func row(_ window: AccountUsage.Window, now: Date) -> some View {
        HStack(spacing: Space.s) {
            Text(window.name).foregroundStyle(Tone.muted).lineLimit(1)
                .frame(width: Self.nameWidth, alignment: .leading)
            UsageBar(fraction: max(0, min(window.used ?? 0, 100)) / 100, high: (window.used ?? 0) > 80)
                .frame(width: Self.barWidth)
            Text(words(window, now: now)).foregroundStyle(Tone.muted).lineLimit(1)
        }
        .help("\(window.name): \(words(window, now: now))")
    }

    private func words(_ window: AccountUsage.Window, now: Date) -> String {
        switch window.use {
        case .unknown(let reason): return reason
        case .known(let used):
            let percent = Int(used)
            let reset = window.resetsAt.map { " · resets \(LimitStop.when($0, now: now))" } ?? ""
            return "\(percent)% used, \(max(0, 100 - percent))% left\(reset)"
        }
    }

    private func status(now: Date) -> String {
        if let unknown = usage.unknown { return "Usage unknown: \(unknown)" }
        let age = RateLimits(readAt: usage.readAt).age(now: now)
        if usage.refresh == .running { return "Refreshing · \(age)" }
        return usage.problem.map { "\($0) · \(age)" } ?? age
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
        let host = NSHostingController(rootView: SettingsView(pane: pane, signIn: { store.signIn($0) }, newCloudAgent: {
            NSApp.sendAction(#selector(AppDelegate.newCloudSession(_:)), to: nil, from: nil)
        }))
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
    @objc func showCloud(_ sender: Any?) { show(.cloud) }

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
            item.isEnabled = account.id != current && email != nil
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
