import Foundation

/// Which account a project's new agents start on, when the user set one ("this repository uses
/// Work"). Kept in Tako's own settings by repository root, like the Cloud choice: `.tako.json` is
/// committed, and an account name is nobody else's business.
enum ProjectAccounts {
    static let key = "projectAccounts"
    /// Tests swap in their own suite.
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    /// Repository root → CLI → account id.
    private static var saved: [String: [String: String]] {
        get { defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:] }
        set { defaults.set(newValue, forKey: key) }
    }

    static func account(root: String, kind: SessionKind) -> String? { saved[root]?[kind.rawValue] }

    /// The account set for `folder`'s project. Asks Git only when some project has one, so call it
    /// off the main thread where possible.
    static func account(folder: String, kind: SessionKind) -> String? { accounts(folder: folder)[kind] }

    static func accounts(folder: String) -> [SessionKind: String] {
        let saved = self.saved
        guard !saved.isEmpty, let root = GitInspector.query(expandTilde(folder))?.mainRoot else { return [:] }
        return Dictionary(uniqueKeysWithValues: (saved[root] ?? [:]).compactMap { raw, id in SessionKind(rawValue: raw).map { ($0, id) } })
    }

    /// Nil goes back to the account picked for new agents.
    static func set(_ id: String?, root: String, kind: SessionKind) {
        var all = saved
        all[root, default: [:]][kind.rawValue] = id
        if all[root]?.isEmpty == true { all[root] = nil }
        saved = all
    }

    /// An account removed from Tako is no project's any more.
    static func forget(_ account: AgentAccount) {
        for (root, kinds) in saved where kinds[account.kind.rawValue] == account.id { set(nil, root: root, kind: account.kind) }
    }
}
