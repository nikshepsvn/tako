import Foundation

/// What the user decided about each account's sign-in and cloud boxes. Asked once per account; a
/// yes counts for whoever was signed in then, so somebody else's sign-in is asked about again.
struct SignInGrants {
    enum Choice: Equatable {
        case shared(owner: String)
        case declined
    }

    static let key = "cloudSignIns"
    private static let holdingKey = "cloudSignInsOnBoxes"
    private static let no = "no"
    var defaults: UserDefaults = .standard

    func sharesAny(_ kind: SessionKind) -> Bool {
        (defaults.dictionary(forKey: Self.key) ?? [:]).contains { $0.key.hasPrefix(kind.rawValue + "/") && $0.value as? String != Self.no }
    }

    /// Boxes that may have an account's sign-in, by account key: when it ends (seconds since 1970),
    /// or 0 for one that doesn't. Kept over restarts: a box can stop with it in memory, and is
    /// cleared when it runs again if sharing has ended.
    var holding: [String: [String: Double]] {
        get { defaults.dictionary(forKey: Self.holdingKey) as? [String: [String: Double]] ?? [:] }
        nonmutating set { defaults.set(newValue.filter { !$0.value.isEmpty }, forKey: Self.holdingKey) }
    }

    subscript(account: AgentAccount) -> Choice? {
        get {
            (defaults.dictionary(forKey: Self.key)?[account.key] as? String).map { $0 == Self.no ? .declined : .shared(owner: $0) }
        }
        nonmutating set {
            var all = defaults.dictionary(forKey: Self.key) ?? [:]
            switch newValue {
            case .shared(let owner)?: all[account.key] = owner
            case .declined?: all[account.key] = Self.no
            case nil: all[account.key] = nil
            }
            defaults.set(all, forKey: Self.key)
        }
    }
}

/// What the user is told and asked. Plain words, and no less than what a box can do with it.
enum SignInWords {
    static let title = "Let cloud agents use this sign-in?"
    static let stop = "You can stop this in Settings › Accounts."
    static let oldToken = "A token from before is still in your Keychain; no box gets it any more."

    static func asking(_ account: AgentAccount, _ seconds: Int) -> String {
        "Tako's window asks whether boxes may use this Mac's \(account.kind.displayName) sign-in. The agent waits up to \(seconds) seconds for that."
    }

    static func unanswered(_ account: AgentAccount) -> String {
        "Nobody has answered yet, so \(account.kind.displayName) signs in on the box itself. Say yes and agents started after that are signed in."
    }

    static func stoppedMeanwhile(_ account: AgentAccount) -> String {
        "You stopped sharing “\(account.name)” while the box was starting, so \(account.kind.displayName) signs in on the box itself."
    }

    /// Sharing ended, but not everything the user was told went through.
    static func notTaken(from boxes: Int) -> String {
        "Nothing more is sent, but \(boxes == 1 ? "1 box" : "\(boxes) boxes") may still have the token: stopped, or out of reach. "
            + "Stopping a box doesn't always clear its memory. Tako takes the token off when the box runs again."
    }

    static func notRemoved(_ account: AgentAccount, _ service: String) -> String {
        "No box gets “\(account.name)”'s token any more, but macOS didn't let Tako remove it from your Keychain. Try again, or delete “\(service)” in Keychain Access."
    }

    static func codex(_ account: AgentAccount, _ access: CodexAccess) -> String {
        """
        Codex, \(account.name)\(access.email.map { " (\($0))" } ?? "")

        Codex then starts signed in on every box you use. Tako sends a box a short-lived access token, not the sign-in itself, and renews it from this Mac.

        Any code that runs on a box can use the account with that token until it ends, on \(date(access.expires)) for this one. A box that is stopped may keep it in memory. \(stop)

        If you don't allow it, Codex asks you to sign in on each box after it starts.
        """
    }

    static func codexKey(_ account: AgentAccount) -> String {
        """
        Codex, \(account.name), runs on an OpenAI API key

        Tako sends the key itself to every box you use. What agents do with it is billed to that key by use, apart from any ChatGPT plan.

        Any code that runs on a box can copy the key, and it works until you delete it at OpenAI. A box that is stopped may keep it in memory. \(stop)

        If you don't allow it, Codex asks you to sign in on each box after it starts.
        """
    }

    static func claude(_ account: AgentAccount) -> String {
        """
        Claude, \(account.name)

        Claude then starts signed in on every box you use, with the token from claude setup-token in your Keychain. It lasts up to a year. Remote Control and claude.ai connectors don't work with it.

        Any code that runs on a box can copy the token, and it works until it ends or you revoke it at claude.ai. \(stop)

        If you don't allow it, Claude asks you to sign in on each box after it starts.
        """
    }

    /// Before sharing ends: what that does and doesn't take back.
    static func stopping(_ account: AgentAccount, until end: Date?) -> String {
        switch account.kind {
        case .claude:
            return "Tako removes the token from your Keychain and sends it to no more boxes. Agents already running keep it until they end, and a copy of it works until you revoke it at claude.ai."
        default:
            return "Tako takes it off the boxes that run now, off stopped ones when they run again, and sends it to no more. A token that was already sent still works until "
                + (end.map(date) ?? "it ends or you delete it") + ", and agents running now may go on using it until then."
        }
    }

    static func date(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

    /// Codex's own words for a sign-in that was refused, near the end of its screen. Its hooks
    /// only say that the turn ended.
    static func refused(_ screen: String) -> Bool {
        let end = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(12)
        let text = end.joined(separator: " ").lowercased()
        return ["access token could not be refreshed", "401 unauthorized", "please log out and sign in again"].contains(where: text.contains)
    }
}

/// A CLI's own sign-in waiting on a box: the page to open, and the code to enter there if it has
/// one. Read from the pane, so the page must be one of the sign-in services' own.
struct BoxLogin: Equatable {
    var page: URL
    var code: String?

    private static let hosts = ["openai.com", "chatgpt.com", "claude.ai", "claude.com", "anthropic.com", "google.com", "antigravity.google"]

    init?(_ screen: String) {
        guard let marker = screen.range(of: BoxSignIn.loginMarker, options: .backwards) else { return nil }
        let rest = String(screen[marker.upperBound...])
        guard let page = Self.link(in: rest, width: screen.split(separator: "\n").map(\.count).max() ?? 0) else { return nil }
        self.page = page
        code = PromptScreen.deviceCode(in: rest)?.code
    }

    /// The first link, put together again where the pane broke it: a line that is full goes on in the next.
    private static func link(in text: String, width: Int) -> URL? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.firstIndex(where: { $0.contains("https://") }), let start = lines[first].range(of: "https://") else { return nil }
        var link = String(lines[first][start.lowerBound...].prefix { !$0.isWhitespace })
        var index = first
        while lines[index].count >= width, lines[index].hasSuffix(link.suffix(1)), index + 1 < lines.count {
            index += 1
            // The rest of a link is alone on its line; words after it are the next thing said.
            let more = lines[index].trimmingCharacters(in: .whitespaces)
            guard !more.isEmpty, !more.contains(where: \.isWhitespace) else { break }
            link += more
        }
        guard let url = URL(string: link), url.scheme == "https", url.user == nil, let host = url.host?.lowercased(),
              hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return url
    }
}
