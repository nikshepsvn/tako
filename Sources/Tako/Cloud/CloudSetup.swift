import Foundation

/// What Settings › Cloud found on this Mac. Presence only: no secret is read to draw the screen.
struct CloudSetupFacts: Equatable, Sendable {
    var hasBoatKey = false
    var sshKey = BoxSSHKey.State.missing
    var hasClaudeToken = false
    var usesClaudeToken = CloudSettings.usesClaudeToken
    /// The user agreed that boxes may use this Mac's Codex sign-in (CloudSignIns).
    var sharesCodex = false
    var hasGitHubCLI = false
    /// Nil when Tako's own record can't be read; it starts no box then.
    var spentToday: Double? = 0
    /// Until when the boxes running now last if nobody extends or stops them; empty with none.
    var runningUntil: [Date] = []

    var isReady: Bool { hasBoatKey && sshKey == .ready }

    static func gather(sshKey: BoxSSHKey, directory: URL, now: Date) -> CloudSetupFacts {
        var facts = CloudSetupFacts()
        facts.hasBoatKey = Vault.hasBoatKey()
        facts.sshKey = sshKey.state
        facts.hasClaudeToken = Vault.has(Vault.claudeTokenService)
        if case .shared? = SignInGrants()[AgentAccount(id: AgentAccount.defaultID, kind: .codex, name: "Default")] { facts.sharesCodex = true }
        facts.hasGitHubCLI = Vault.githubCLI != nil
        let ledger = try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
        facts.spentToday = ledger?.spentToday(now: now)
        facts.runningUntil = (ledger?.runs ?? []).filter { $0.isOpen(at: now) }.map(\.deadline)
        return facts
    }
}

/// One line of the screen: what it is, whether it's there, and what it means either way.
struct CloudSetupRow: Equatable {
    enum Item: CaseIterable { case boatKey, sshKey, claude, codex, agy }
    enum State: Equatable {
        case done
        /// No box can start without it.
        case missing
        /// Boxes work without it, with more to do on each.
        case optional
        /// Nothing to do here: it happens on each box.
        case onBox

        var word: String {
            switch self {
            case .done: return "Done"
            case .missing: return "Missing"
            case .optional: return "Not set"
            case .onBox: return "On each box"
            }
        }
    }

    var item: Item
    var state: State
    var title: String
    var detail: String

    static func row(_ item: Item, _ facts: CloudSetupFacts) -> CloudSetupRow {
        let path = abbreviateHome(CloudTransport.keyPath)
        switch item {
        case .boatKey:
            return CloudSetupRow(item: item, state: facts.hasBoatKey ? .done : .missing, title: "boat API key", detail: facts.hasBoatKey
                ? "In your Keychain. It stays on this Mac; no box gets it."
                : "Boxes come from boat.dev, on your own account. Make a key there with the “ci” preset, then paste it here.")
        case .sshKey:
            let detail: String
            switch facts.sshKey {
            case .ready: detail = "\(path). Tako connects to your boxes with it."
            case .missing: detail = "Tako connects to boxes with a key of its own. It will be made at \(path)."
            case .noPublicKey: detail = "\(path) is there without its public half, which Tako can write from it."
            case .noPrivateKey: detail = "\(path).pub is there without its private key. Tako doesn't replace it: move it away, then make a new pair."
            }
            return CloudSetupRow(item: item, state: facts.sshKey == .ready ? .done : .missing, title: "SSH key", detail: detail)
        case .claude where !facts.usesClaudeToken:
            return CloudSetupRow(item: item, state: .onBox, title: "Claude",
                                 detail: "Its card opens the sign-in page. Tako clears saved logins before stopping a box.")
        case .claude:
            return CloudSetupRow(item: item, state: facts.hasClaudeToken ? .done : .optional, title: "Claude", detail: facts.hasClaudeToken
                ? "Its token is in your Keychain and goes to each cloud agent as it starts. Code on a box can use it."
                : "Without a token, Claude signs in on each box after it starts: its card opens the page. A token spares you that. It takes a Claude subscription; code on a box can use the token.")
        case .codex:
            return CloudSetupRow(item: item, state: facts.sharesCodex ? .done : .onBox, title: "Codex", detail: facts.sharesCodex
                ? "Boxes get a short-lived access token, never the sign-in itself, and this Mac renews it. Code on a box can use it. Stop it in Accounts."
                : "Nothing to set up. Your first cloud Codex asks whether boxes may use this Mac's sign-in; if not, it signs in on each box after it starts.")
        case .agy:
            return CloudSetupRow(item: item, state: .onBox, title: "agy",
                                 detail: "Its sign-in can't leave the Mac's Keychain, so it signs in on each box after it starts: its card opens the page. Tako doesn't install agy.")
        }
    }
}

/// Settings › Cloud: everything a first cloud agent needs, done without a terminal command.
/// Nothing here starts a box or asks boat for anything but whether it takes a key.
@MainActor
final class CloudSetup: ObservableObject {
    /// Outlives the window, so a sign-in begun in a pane can be finished after closing Settings.
    static let shared = CloudSetup()

    /// What happened with the last thing the user did on a row.
    enum Notice: Equatable {
        case working(String)
        case good(String)
        case warning(String)
        case failed(String)

        var text: String {
            switch self {
            case .working(let text), .good(let text), .warning(let text), .failed(let text): return text
            }
        }
    }

    /// Nil until the first look.
    @Published private(set) var facts: CloudSetupFacts?
    @Published private(set) var notices: [CloudSetupRow.Item: Notice] = [:]
    /// Projects set to Cloud that no box can read without this Mac's GitHub sign-in. GitHub is
    /// asked again after ten minutes, or for other projects: the screen refreshes much more often.
    @Published private(set) var privateProjects: [String] = []
    private var lookedAt: (projects: Set<String>, at: Date)?
    /// The pane with `claude setup-token` was opened from here.
    @Published private(set) var connectingClaude = false

    private let availability: CloudAvailability
    private let sshKey: BoxSSHKey
    private let directory: URL
    private let now: @Sendable () -> Date
    private let checkKey: @Sendable (String) async throws -> BoatProvider.KeyCheck
    private let findPrivate: @Sendable (Set<String>) -> [String]
    private var looks = 0
    private var isPreview = false

    init(availability: CloudAvailability? = nil, sshKey: BoxSSHKey = BoxSSHKey(), directory: URL = CloudSessions.directory,
         now: @escaping @Sendable () -> Date = { Date() },
         checkKey: @escaping @Sendable (String) async throws -> BoatProvider.KeyCheck = { key in try await BoatProvider(apiKey: { key }).checkKey() },
         findPrivate: @escaping @Sendable (Set<String>) -> [String] = { TestHost.isActive ? [] : GitHubAccess.privateProjects($0) }) {
        self.findPrivate = findPrivate
        self.availability = availability ?? .shared
        self.sshKey = sshKey
        self.directory = directory
        self.now = now
        self.checkKey = checkKey
    }

    /// Shows `facts` and never looks, for pictures of the screen.
    convenience init(preview facts: CloudSetupFacts) {
        self.init(availability: CloudAvailability(lookup: { false }, sshKey: { false }))
        self.facts = facts
        isPreview = true
    }

    func row(_ item: CloudSetupRow.Item) -> CloudSetupRow { .row(item, facts ?? CloudSetupFacts()) }
    func isBusy(_ item: CloudSetupRow.Item) -> Bool { if case .working = notices[item] { return true } else { return false } }

    func refresh() async {
        guard !isPreview else { return }
        looks += 1
        let look = looks
        let sshKey = sshKey, directory = directory, now = now()
        let found = await Task.detached { CloudSetupFacts.gather(sshKey: sshKey, directory: directory, now: now) }.value
        if look == looks, facts != found { facts = found }
        await availability.refresh()
        await lookAtProjects()
    }

    private func lookAtProjects() async {
        let roots = CloudSettings.cloudRoots
        if let lookedAt, lookedAt.projects == roots, now().timeIntervalSince(lookedAt.at) < 600 { return }
        lookedAt = (roots, now())
        let found = await Task.detached { [findPrivate] in findPrivate(roots) }.value
        if roots == lookedAt?.projects { privateProjects = found }
    }

    // MARK: - boat key

    /// Saved only once boat has taken it. True when it was.
    func saveBoatKey(_ text: String) async -> Bool {
        guard !isBusy(.boatKey) else { return false }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Checked before it is sent anywhere: another service's secret is none of boat's business.
        guard Vault.isPlainToken(key), key.hasPrefix("boat_") || key.hasPrefix("box_") else {
            notices[.boatKey] = .failed("That isn't a boat API key: they start with “boat_” and have no spaces. Nothing was sent or saved.")
            return false
        }
        notices[.boatKey] = .working("Asking boat…")
        let check: BoatProvider.KeyCheck
        do {
            check = try await checkKey(key)
        } catch {
            notices[.boatKey] = .failed("Not saved. " + Self.words(error, hiding: key))
            return false
        }
        guard await store(key, Vault.boatService, for: .boatKey) else { return false }
        switch check.canStart {
        case true?: notices[.boatKey] = .good("boat accepted the key.")
        case false?:
            notices[.boatKey] = .warning("boat accepted the key, but your account can't start a box now"
                + (check.reason.map { ": " + BoxText.printable($0) } ?? "") + ". Check your plan on boat.dev.")
        case nil: notices[.boatKey] = .good("boat accepted the key. It may not read your account, so whether your plan can start a box shows with the first one.")
        }
        await refresh()
        return true
    }

    /// What to say before the key goes: without it Tako can't stop what runs.
    var boatKeyRemovalWarning: String {
        let running = facts?.runningUntil ?? []
        let kept = "Your boxes stay on your boat account, but no cloud agent can start or reconnect until a key is added again. boat shows a key only once."
        guard let last = running.max() else { return kept }
        let boxes = running.count == 1 ? "A box is running. Without the key Tako can't stop it; boat does by itself" : "\(running.count) boxes are running. Without the key Tako can't stop them; boat does by itself"
        return "\(boxes) at \(last.formatted(date: .omitted, time: .shortened)) at the latest. \(kept)"
    }

    // MARK: - SSH key

    func makeSSHKey() async {
        guard !isBusy(.sshKey) else { return }
        notices[.sshKey] = .working("Making the key…")
        let sshKey = sshKey
        do {
            try await Task.detached { try sshKey.make() }.value
            notices[.sshKey] = nil
        } catch {
            notices[.sshKey] = .failed(Self.words(error))
        }
        await refresh()
    }

    // MARK: - Claude

    /// This screen is for the default account; the others have theirs in Accounts.
    private static let claude = AgentAccount(id: AgentAccount.defaultID, kind: .claude, name: "Default")

    func connectClaude(openPane: () -> Void) {
        openPane()
        connectingClaude = true
        notices[.claude] = nil
    }

    func cancelClaude() {
        connectingClaude = false
        notices[.claude] = nil
    }

    func saveClaudeToken(_ text: String) async -> Bool {
        guard !isBusy(.claude) else { return false }
        let token = Self.unwrapped(text)
        guard Vault.isPlainToken(token) else {
            notices[.claude] = .failed("That isn't a token: it has characters a token never has. Copy only the token, all of it. Nothing was saved.")
            return false
        }
        if token.hasPrefix("sk-ant-api") || token.hasPrefix("boat_") || token.hasPrefix("box_") {
            notices[.claude] = .failed("That is an API key, not the token `claude setup-token` prints. Nothing was saved.")
            return false
        }
        notices[.claude] = .working("Saving…")
        guard await store(token, Vault.claudeTokenService, for: .claude) else { return false }
        connectingClaude = false
        await CloudSignIns.shared.share(Self.claude)
        notices[.claude] = .good("Saved. Claude uses it the next time a cloud agent starts; only then does it show whether it works. You can close the pane that shows it.")
        await refresh()
        return true
    }

    /// A long token that a narrow pane broke over several lines, in one piece again: only when
    /// every part but the last is equally long, as a wrapped line is. Anything else stays as it
    /// was pasted, and is refused.
    nonisolated static func unwrapped(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count > 1, let width = parts.first?.count, width >= 20, let last = parts.last, last.count <= width,
              parts.dropLast().allSatisfy({ $0.count == width }) else { return text }
        return parts.joined()
    }

    // MARK: - Keychain

    func remove(_ item: CloudSetupRow.Item) async {
        let service: String
        switch item {
        case .boatKey: service = Vault.boatService
        case .claude: service = Vault.claudeTokenService
        case .sshKey, .codex, .agy: return
        }
        guard !isBusy(item) else { return }
        notices[item] = .working("Removing…")
        do {
            try await Task.detached { try Vault.remove(service) }.value
            if item == .claude { await CloudSignIns.shared.tokenRemoved(Self.claude) }
            notices[item] = nil
        } catch {
            notices[item] = .failed(Self.words(error))
        }
        await refresh()
    }

    private func store(_ value: String, _ service: String, for item: CloudSetupRow.Item) async -> Bool {
        do {
            try await Task.detached { try Vault.save(value, service: service) }.value
            return true
        } catch {
            notices[item] = .failed(Self.words(error, hiding: value))
            await refresh()
            return false
        }
    }

    /// An error in words, without the secret should an answer repeat it.
    private static func words(_ error: Error, hiding secret: String? = nil) -> String {
        let text = BoxText.printable("\(error)")
        return secret.map { text.replacingOccurrences(of: $0, with: "…") } ?? text
    }
}
