import Foundation

/// A cloud computer an agent project runs on. Tako needs only this much of any provider: its
/// lifecycle, where to reach it, and a way to run one command with secrets that never land on
/// its disk. boat is the first provider; the protocol keeps a closer one possible.
protocol BoxProvider: Sendable {
    func create(_ request: BoxCreateRequest) async throws -> BoxInfo
    func info(_ id: String) async throws -> BoxInfo
    func resume(_ id: String, ttlSeconds: Int) async throws
    func stop(_ id: String) async throws
    func fork(_ id: String) async throws -> BoxInfo
    /// Moves the auto-stop to now + ttl, never earlier than it already is.
    func extend(_ id: String, ttlSeconds: Int) async throws
    func delete(_ id: String) async throws
    /// Boxes carrying a label, to find a project's box when Tako's own record is gone.
    func list(label: String, value: String) async throws -> [BoxInfo]
    /// Authorizes a public key for SSH and returns where to connect and the host key to pin.
    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess
    /// Runs one command as the box user. `env` and `stdin` are not kept in the box's history.
    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult
}

struct BoxCreateRequest: Equatable {
    var name: String
    var ttlSeconds: Int
    var labels: [String: String]
    var env: [String: String] = [:]
}

enum BoxState: String, Equatable {
    case initializing = "init"
    case provisioning, provisioned, cloning, ready, idle, running, archiving, archived, error, cancelled
    case unknown

    /// Accepts commands and SSH.
    var isUp: Bool { self == .ready || self == .idle || self == .running }
    /// On its way up; poll until it is.
    var isStarting: Bool { [.initializing, .provisioning, .provisioned, .cloning].contains(self) }
    /// Stopped (boat calls it archived): resume it.
    var isStopped: Bool { self == .archived || self == .error }
}

struct BoxInfo: Equatable {
    var id: String
    var name: String
    var state: BoxState
    /// The machine's own address: IPv6 on boat, reachable directly for mosh.
    var ip: String?
    /// IPv4 `host:port` NAT to the SSH server, for when the Mac has no IPv6 route.
    var sshEndpoint: String?
    var ttlSeconds: Int?
    var archiveAfter: Date?
}

struct BoxAccess: Equatable {
    var user: String
    var ip: String?
    var sshEndpoint: String?
    /// "ssh-ed25519 AAAA…", pinned in a known_hosts file under a stable alias.
    var hostKey: String?
}

struct BoxCommandResult: Equatable {
    var exitCode: Int?
    var stdout: String
    var stderr: String
    var timedOut: Bool

    var succeeded: Bool { exitCode == 0 && !timedOut }
}

/// Every provider failure Tako can name. Limits are their own case so a pane can say exactly
/// which one was hit instead of retrying into it.
enum BoxError: Error, Equatable, CustomStringConvertible {
    case noAPIKey
    case unauthorized(String)
    /// 429 or a trial/plan 4xx: concurrent boxes, start rate, compute hours, machine size.
    case limit(code: String, message: String, retryAfter: Int?)
    case notFound(String)
    case conflict(code: String, message: String)
    case http(status: Int, code: String, message: String)
    case transport(String)
    case badResponse(String)
    case timedOut(String)
    case command(String)
    /// The project has no running box, and nobody asked to start one.
    case stopped

    var description: String {
        switch self {
        case .noAPIKey:
            return "No boat API key: add it to the Keychain as service tako-boat-api-key (account \(NSUserName()))"
        case .unauthorized(let message): return "boat refused the API key: \(message)"
        case .limit(let code, let message, let retry):
            return "boat limit reached (\(code)): \(message)" + (retry.map { " Retry in \($0) s." } ?? "")
        case .notFound(let id): return "Box \(id) no longer exists"
        case .conflict(let code, let message): return "boat: \(message) (\(code))"
        case .http(let status, let code, let message): return "boat answered \(status) \(code): \(message)"
        case .transport(let message): return "Couldn't reach boat: \(message)"
        case .badResponse(let message): return "Unexpected answer from boat: \(message)"
        case .timedOut(let what): return "Timed out waiting for \(what)"
        case .command(let message): return message
        case .stopped: return "this project's box is stopped"
        }
    }

    var isNotFound: Bool { if case .notFound = self { return true } else { return false } }
}
