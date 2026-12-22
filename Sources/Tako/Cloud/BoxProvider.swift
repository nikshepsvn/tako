import Foundation

/// A cloud computer an agent project runs on. Tako needs only this much of any provider: its
/// lifecycle, where to reach it, and a way to run one command with secrets that never land on
/// its disk. boat is the first provider; the protocol keeps a closer one possible.
protocol BoxProvider: Sendable {
    func create(_ request: BoxCreateRequest) async throws -> BoxInfo
    func info(_ id: String) async throws -> BoxInfo
    /// `size`: the machine to come back on; nil keeps the one it had.
    func resume(_ id: String, ttlSeconds: Int, size: BoxSize?) async throws
    func stop(_ id: String) async throws
    /// A new box with everything on `id`'s disk, under the request's own labels.
    func fork(_ id: String, _ request: BoxCreateRequest) async throws -> BoxInfo
    /// Moves the auto-stop to now + ttl, never earlier than it already is.
    func extend(_ id: String, ttlSeconds: Int) async throws
    func delete(_ id: String) async throws
    /// Boxes carrying a label, to find a project's box when Tako's own record is gone.
    func list(label: String, value: String) async throws -> [BoxInfo]
    /// Authorizes a public key for SSH and returns where to connect and the host key to pin.
    func authorizeSSH(_ id: String, publicKey: String) async throws -> BoxAccess
    /// Runs one command as the box user. `env` and `stdin` are not kept in the box's history.
    func run(_ id: String, command: String, env: [String: String], stdin: String?, timeoutSeconds: Int) async throws -> BoxCommandResult
    /// Starts one command that may take longer than a request can wait, and returns its id.
    func start(_ id: String, command: String, env: [String: String], stdin: String?) async throws -> Int
    /// A started command's result, or what it has printed so far.
    func status(_ id: String, process: Int) async throws -> BoxCommandStatus
    /// Stops a started command.
    func cancel(_ id: String, process: Int) async throws
    /// How many boxes the account may run at once; nil when the provider doesn't say.
    func limits() async throws -> BoxAccountLimits?
}

extension BoxProvider {
    func limits() async throws -> BoxAccountLimits? { nil }
}

struct BoxAccountLimits: Equatable, Sendable {
    var mostBoxes: Int?
    var activeBoxes: Int?
    var canStart: Bool?
    var reason: String?
    /// Starts in the plan, wherever they were made from.
    var minute = Window()
    var hour = Window()
    var day = Window()
    /// What the next start costs: 0 while it is included, nil when boat would refuse it.
    var nextStartDollars: Double?
    /// The most a start costs on this plan.
    var highestStartDollars: Double?
}

extension BoxProvider {
    func resume(_ id: String, ttlSeconds: Int) async throws { try await resume(id, ttlSeconds: ttlSeconds, size: nil) }

    /// A started command's result, or nil while it still runs.
    func result(_ id: String, process: Int) async throws -> BoxCommandResult? {
        guard case .done(let result) = try await status(id, process: process) else { return nil }
        return result
    }
}

enum BoxCommandStatus: Equatable {
    case running(stdout: String)
    case done(BoxCommandResult)
}

/// Saved until its outcome is known: sending the same request again, key and all, returns the
/// box the first one made instead of billing a second.
struct BoxCreateRequest: Codable, Equatable {
    var name: String
    var ttlSeconds: Int
    var labels: [String: String]
    var env: [String: String] = [:]
    var idempotencyKey = UUID().uuidString
    /// The machine to start on; nil is boat's default, or the source's for a fork.
    var size: BoxSize?
    /// The stopped box this one is a copy of; nil for a new, empty one.
    var forkOf: String?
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
    var labels: [String: String] = [:]
    /// Set once the stopped box's disk is gone: it can never be resumed.
    var dataExpiredAt: Date?
    /// How the machine's size multiplies the hourly price.
    var billingMultiplier: Double?
    /// Why the box is in the `error` state.
    var failure: String?
    /// Set while the box is stopped, by whatever stopped it.
    var stoppedAt: Date?
    var size: BoxSize?

    /// Stopped as boat documents it: archived, removed for good, or not up and saying since when.
    var hasStopped: Bool {
        state == .archived || state == .cancelled || (stoppedAt != nil && !state.isUp && !state.isStarting)
    }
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
    /// Too many starts in one of boat's windows ("minute", "hour" or "day"). This one didn't count.
    case startRate(limit: Int?, window: String?, retryAfter: Int)
    case notFound(String)
    case conflict(code: String, message: String)
    /// boat says to ask again shortly (`BoxRetry` does).
    case temporary(code: String, message: String, retryAfter: Int?)
    case http(status: Int, code: String, message: String)
    case transport(String)
    case badResponse(String)
    case timedOut(String)
    case command(String)
    /// The project has no running box, and nobody asked to start one.
    case stopped
    /// Tako's own daily limit leaves no room to start or keep a box.
    case dailyLimit(spent: Double, limit: Double)
    /// The start costs extra at boat, and the user hasn't agreed to it: they said no, or nobody could ask them.
    case extraStart(dollars: Double, reason: String, declined: Bool)
    /// Nobody knows what the start costs, and the user hasn't agreed to that. `dollars`: the most it can be.
    case unpricedStart(dollars: Double, gap: PriceGap, StartRefusal)
    /// The project's box is gone with what was on it. A new, empty one needs the user's yes.
    case lost(String)

    var description: String {
        switch self {
        case .noAPIKey:
            return "No boat API key. " + CloudSettings.setupHint
        case .unauthorized(let message): return "boat refused the API key: \(message)"
        case .limit(let code, let message, let retry):
            return "boat limit reached (\(code)): \(message)" + (retry.map { " Retry in \($0) s." } ?? "")
        case .startRate(_, _, let seconds):
            return "\(startRule ?? ""). Try again in " + (seconds < 120 ? "\(seconds) s" : "\((seconds + 59) / 60) min")
        case .notFound(let id): return "Box \(id) no longer exists"
        case .conflict(let code, let message): return "boat: \(message) (\(code))"
        case .temporary(let code, let message, _): return "boat is still not ready: \(message) (\(code)). Try again in a minute"
        case .http(let status, let code, let message): return "boat answered \(status) \(code): \(message)"
        case .transport(let message): return "Couldn't reach boat: \(message)"
        case .badResponse(let message): return "Unexpected answer from boat: \(message)"
        case .timedOut(let what): return "Timed out waiting for \(what)"
        case .command(let message): return message
        case .stopped: return "this project's box is stopped"
        case .dailyLimit(let spent, let limit):
            return "today's limit for cloud boxes is reached (\(CloudSettings.dollars(spent)) of \(CloudSettings.dollars(limit))). "
                + "It starts again at midnight. " + CloudSettings.raiseTodayHint + CloudSettings.raiseLimitHint
        case .extraStart(let dollars, let reason, let declined):
            let what = "starting this box costs \(CloudSettings.dollars(dollars)) extra, because \(reason). Nothing was started. "
            return what + (declined ? "You can try again later" : "Only the user can agree to that, on this Mac and not in Phone Mode: press Return in this pane to be asked")
        case .unpricedStart(let dollars, let gap, let refusal):
            let what = (gap == .noAnswer ? "boat hasn't said whether starting this box costs extra" : "this boat key can't read whether starting this box costs extra")
                + ". It can be up to \(CloudSettings.dollars(dollars)). Nothing was started. "
            switch refusal {
            case .declined: return what + "You can try again later"
            case .nobody: return what + "Only the user can agree to that, on this Mac and not in Phone Mode: press Return in this pane to be asked"
            case .unanswered: return what + "The question wasn't answered: press Return in this pane to be asked again"
            }
        case .lost(let message): return message
        }
    }

    /// "boat allows 12 starts a minute"; nil for every other error.
    var startRule: String? {
        guard case .startRate(let limit, let window, _) = self else { return nil }
        guard let limit, let window, ["minute", "hour", "day"].contains(window) else { return "boat allows no more starts right now" }
        return "boat allows \(limit) starts \(window == "hour" ? "an" : "a") \(window)"
    }

    /// Asking again later can work, without the user doing anything.
    var isTemporary: Bool {
        switch self {
        case .temporary: return true
        case .conflict(let code, _): return code == "sandbox_resuming"
        default: return false
        }
    }

    /// The request's outcome is unknown: it may have reached boat.
    var isUncertain: Bool {
        switch self {
        case .transport, .timedOut, .temporary, .badResponse: return true
        case .http(let status, _, _): return status >= 500
        default: return false
        }
    }

    var isNotFound: Bool { if case .notFound = self { return true } else { return false } }
}
