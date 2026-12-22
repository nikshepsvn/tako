import SwiftUI

/// What the user can do about an agent that stopped on a usage limit or a lost sign-in, on its
/// card: another of their accounts, waiting for the reset, another model. Nothing is picked for
/// them; each account shows what it has used and how old that reading is.
struct LimitActions: View {
    @ObservedObject var session: TerminalSession
    let store: SessionStore
    @State private var others: [AgentAccount] = []

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Space.xs) { buttons }
                VStack(alignment: .leading, spacing: Space.xs) { buttons }
            }
            if session.limitStop != nil, others.count == 1, let account = others.first {
                Text("\(account.name): \(usage(account))")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(2)
            }
        }
        .onAppear(perform: findAccounts)
        .onChange(of: session.spec.account) { findAccounts() }
        // Signing in happens in another terminal or window.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in findAccounts() }
    }

    @ViewBuilder private var buttons: some View {
        if session.signInNeeded, session.spec.isCloud {
            CloudSignInButton(session: session, store: store, signIns: .shared)
        } else if session.signInNeeded {
            Button("Sign In") { store.signIn(AccountStore.shared.given(session.spec.account, kind: session.kind)) }
                .buttonStyle(.secondaryAction)
                .help("Opens a terminal that signs this agent's account in. Restart the agent if it still says signed out afterwards.")
        }
        if let stop = session.limitStop {
            if case .model = stop.scope {
                Button("Switch Model") {
                    store.select(session)
                    if !session.openModelPicker() { NSSound.beep() }
                }
                .buttonStyle(.secondaryAction)
                .help("Only this model is at its limit. Opens the agent's own model picker.")
            }
            if others.count == 1, let account = others.first {
                Button("Continue on \(account.name)") { store.requestMove(session, to: account) }
                    .buttonStyle(.secondaryAction)
                    .help("Takes this conversation to your \(account.name) account and tells the agent to carry on there")
            } else if others.count > 1 {
                Menu("Continue on…") {
                    ForEach(others) { account in
                        Button("\(account.name) · \(usage(account))") { store.requestMove(session, to: account) }
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.secondaryAction)
                .fixedSize()
                .help("Takes this conversation to another of your accounts and tells the agent to carry on there")
            }
            if let reset = store.rateLimitReset(for: session), session.resumeAt == nil {
                Button("Continue \(LimitStop.moment(reset))") { store.continueAtReset(session) }
                    .buttonStyle(.secondaryAction)
                    .help("Tell the agent to carry on once the usage limit resets")
            }
        }
    }

    private func usage(_ account: AgentAccount) -> String {
        store.accountLimits[account.key]?.summary() ?? "usage not read yet"
    }

    /// The user's other accounts for this CLI that are signed in.
    private func findAccounts() {
        let current = session.spec.account ?? AgentAccount.defaultID
        others = AccountStore.shared.accounts(for: session.kind).filter { $0.id != current && AccountStore.signedInEmail($0) != nil }
    }

    /// The card's line while a continue is scheduled.
    static func waiting(until date: Date, now: Date = Date()) -> String {
        date > now ? "Continues \(LimitStop.moment(date, now: now))" : "The limit has reset · continues once its prompt is free"
    }
}
