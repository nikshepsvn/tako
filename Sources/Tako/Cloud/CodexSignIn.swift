import CryptoKit
import Foundation

/// A Codex account's access token, as this Mac's Codex gives it: good for a while, for one ChatGPT
/// workspace, and no use for getting another.
struct CodexAccess: Equatable, Sendable {
    let token: Secret
    let workspace: String
    let expires: Date
    /// When this Mac asks for the next one: with half its life left, at most four hours before the
    /// end. A box runs up to two hours without this Mac, and Codex wants five minutes to spare.
    let renewAt: Date
    var email: String?

    static let renewAhead: TimeInterval = 4 * 3600

    /// Nil unless the token says whose it is and when it ends: one that ends unseen can't be renewed.
    init?(_ token: String) {
        guard Vault.isPlainToken(token), let claims = Self.claims(token), let end = claims["exp"] as? Double,
              let workspace = (claims["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_account_id"] as? String,
              Vault.isPlainToken(workspace) else { return nil }
        self.token = Secret(token)
        self.workspace = workspace
        expires = Date(timeIntervalSince1970: end)
        let life = (claims["iat"] as? Double).map { max(0, end - $0) } ?? 0
        renewAt = expires.addingTimeInterval(-min(life > 0 ? life / 2 : Self.renewAhead, Self.renewAhead))
        email = (claims["https://api.openai.com/profile"] as? [String: Any])?["email"] as? String
    }

    /// The middle part of a JWT. Read for its dates and names only, so nothing is verified.
    static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        return Data(base64Encoded: body).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    }
}

/// Asks this Mac's own Codex for an account's access token (`getAuthStatus` on its app-server). The
/// Mac stays the only place that refreshes: Codex does that itself, under its own lock, and its
/// answer has no field for the refresh token. Tako never opens the sign-in file.
enum CodexSignIn {
    enum Answer: Equatable, Sendable {
        case access(CodexAccess)
        /// The account runs on an API key, billed by use.
        case apiKey(Secret)
        case signedOut
        /// A sign-in Codex doesn't hand out (a company's access token or agent identity).
        case notShareable
        case notInstalled
        case noAnswer
    }

    /// Blocks while Codex answers; call off the main thread. `refresh`: get a new token now.
    static func read(_ account: AgentAccount, refresh: Bool) -> Answer {
        let path = InstalledAgents.loginPATH() ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let executable = SignInCheck.executable(account.kind.rawValue, path: path) else { return .notInstalled }
        return ask(executable, environment: AccountProbe.environment(account, path: path), refresh: refresh)
    }

    static func ask(_ executable: String, environment: [String: String], refresh: Bool) -> Answer {
        // Time enough for a slow network: ending Codex halfway through a refresh could lose the new
        // sign-in after the old one is spent.
        answer(from: AccountProbe.askCodex(executable, environment: environment, "getAuthStatus",
                                           params: ["includeToken": true, "refreshToken": refresh], timeout: refresh ? 180 : 30))
    }

    static func answer(from json: [String: Any]?) -> Answer {
        guard let result = json?["result"] as? [String: Any] else { return .noAnswer }
        let token = result["authToken"] as? String
        switch result["authMethod"] as? String {
        case nil: return .signedOut
        // No token although signed in: Codex couldn't refresh it, and says to sign in again.
        case "chatgpt": return token.map { CodexAccess($0).map(Answer.access) ?? .notShareable } ?? .signedOut
        case "apikey": return token.flatMap { Vault.isPlainToken($0) ? .apiKey(Secret($0)) : nil } ?? .signedOut
        default: return .notShareable
        }
    }

    /// When the account's sign-in last changed here, without opening it; nil when Codex keeps it
    /// in the Keychain, where only the token's own end says when to look again.
    static func changedAt(_ account: AgentAccount) -> Date? {
        let file = account.homeDirectory.appendingPathComponent("auth.json").resolvingSymlinksInPath()
        return (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// Whose sign-in it is, for telling when somebody else signed in, without keeping their name.
    static func owner(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
