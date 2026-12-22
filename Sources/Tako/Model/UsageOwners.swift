import CryptoKit
import Foundation

/// Whose usage Tako holds. An account is a folder, and someone else can sign in to it, also while
/// Tako is closed; what was read before that is not theirs. Saved beside the readings.
struct UsageOwners: Codable, Equatable {
    enum Meeting { case first, same, another }

    /// How long a reading is taken at its word before who is signed in is looked up again.
    static let trustedFor: TimeInterval = 60

    /// By account key, a hash of who its readings are from: never the address itself. Stays while
    /// the account is signed out, so whoever signs in next is still compared.
    private(set) var hashes: [String: String] = [:]
    /// By account key, when its session logs start to count. Older lines came along with a moved
    /// conversation, or are from whoever was signed in before.
    private(set) var logsFrom: [String: Date] = [:]
    private var checkedAt: [String: Date] = [:]

    private enum CodingKeys: String, CodingKey { case hashes, logsFrom }

    /// Notes who is signed in to `account`, and says whether that is somebody new.
    mutating func meet(_ email: String, of account: AgentAccount, now: Date = Date()) -> Meeting {
        let hash = Self.hash(email, of: account), known = hashes[account.key]
        checkedAt[account.key] = now
        guard known != hash else { return .same }
        hashes[account.key] = hash
        guard known != nil else { return .first }
        startLogs(of: account, now: now)
        return .another
    }

    /// From now on only what `account`'s logs say from here counts. Rounded up: log times are
    /// compared by whole seconds, and are saved so.
    mutating func startLogs(of account: AgentAccount, now: Date = Date()) {
        logsFrom[account.key] = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.up))
    }

    /// Whether a log line written at `date` is about `account`. One without a time can't be told
    /// apart from an older one.
    func counts(logAt date: Date?, for account: AgentAccount) -> Bool {
        guard let start = logsFrom[account.key] else { return true }
        return date.map { $0 >= start } ?? false
    }

    /// Whether it is time to look again; counts as looking.
    mutating func isDue(_ account: AgentAccount, now: Date = Date()) -> Bool {
        if let last = checkedAt[account.key], abs(now.timeIntervalSince(last)) < Self.trustedFor { return false }
        checkedAt[account.key] = now
        return true
    }

    /// Adds what was saved. It wins: the readings coming back with it are from its owners.
    mutating func restore(_ saved: UsageOwners) {
        hashes.merge(saved.hashes) { _, saved in saved }
        logsFrom.merge(saved.logsFrom) { max($0, $1) }
    }

    /// Salted with the account, so one address on two accounts doesn't show as such.
    private static func hash(_ email: String, of account: AgentAccount) -> String {
        SHA256.hash(data: Data("\(account.key)\n\(email.lowercased())".utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
