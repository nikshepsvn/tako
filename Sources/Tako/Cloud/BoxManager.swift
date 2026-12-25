import CryptoKit
import Foundation
import os

/// A repository that runs on a box: its main checkout on the Mac, named for the box.
struct CloudProject: Hashable, Sendable {
    /// The main checkout's root on the Mac (a worktree's parent repository).
    var root: String
    /// The repository's folder name; the clone lives at ~/work/<name> on the box.
    var name: String
    /// Which of the project's boxes, from 1 (`BoxPlaces`).
    var box = 1

    /// The box's key in Tako's files and boat's labels: the project's own for its first box.
    var key: String { Self.key(projectKey, box: box) }

    /// Stable across renames of the label and safe in boat labels and file names.
    var projectKey: String {
        let digest = SHA256.hash(data: Data(root.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// How a pane reaches its box: mosh to the IPv6 address, else ssh through the IPv4 NAT port.
/// The host key is pinned under a per-box alias, since the address changes on every resume.
struct BoxEndpoint: Equatable, Sendable {
    var boxID: String
    var user: String
    var ipv6: String?
    var host4: String?
    var port4: Int?
    var hostKeyAlias: String
    var knownHostsPath: String
}

/// What Tako remembers per box in `cloud/boxes.json`, by `CloudProject.key`.
struct BoxRecord: Codable, Equatable {
    var boxID: String
    /// The `BoxBootstrap.version` last run on this box; nil until it has run.
    var bootstrapVersion: Int?
    /// Work on the box that exists nowhere else, as last seen.
    var work: BoxWork?
    /// When boat says it stopped, falling back to when Tako saw it stop. boat keeps a stopped box's disk for `BoxManager.diskKeptDays`.
    var stoppedAt: Date?
    /// True only when the last stop verified removal of the managed credential files.
    /// An older record or a provider-initiated stop has no verification.
    var credentialsCleared: Bool?
    /// tmux sessions of panes closed while the box couldn't be told, to end on its next setup.
    var ended: [String]?
    /// boat refused to resume it because its disk is gone, which its state alone doesn't show.
    var expired: Bool?
    /// Set on the prepared box alone, once it can be copied, or when it can't.
    var golden: GoldenBox.State?
}

/// Commits, files and stashes on a box that no remote has.
struct BoxWork: Codable, Equatable, Sendable {
    var unpushed: Int
    var changed: Int
    /// Nil in records from before Tako counted them.
    var stashes: Int?
    /// git couldn't read all of it, so there may be more than the numbers say.
    var isUnread: Bool?
    /// Folders of installed packages weren't looked into (`BoxSnapshot.installed`).
    var isPartial: Bool?
    var checkedAt: Date

    var isEmpty: Bool { counts.isEmpty && isUnread != true }
    /// "3 unpushed commits, 2 changed files and work Tako can't read".
    var summary: String { Self.list(counts + (isUnread == true ? ["work Tako can't read"] : [])) }
    /// "3 unpushed commits and 2 changed files"; empty when nothing was seen.
    var seen: String { Self.list(counts) }

    private static func list(_ parts: [String]) -> String {
        parts.count < 2 ? parts.joined() : parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    }

    private var counts: [String] {
        func count(_ number: Int, _ one: String, _ many: String) -> String? { number > 0 ? "\(number) \(number == 1 ? one : many)" : nil }
        return [count(unpushed, "unpushed commit", "unpushed commits"), count(changed, "changed file", "changed files"),
                count(stashes ?? 0, "stash", "stashes")].compactMap { $0 }
    }
}

/// What the Mac knows about a project's agents when it decides whether their box stays up.
struct BoxActivity: Equatable, Sendable {
    /// A pane of the project is open.
    var hasPanes = true
    /// An agent works, by its hooks or by what its processes do.
    var working = false
    /// The last thing that showed someone is there: a hook, output, CPU time.
    var lastSign: Date?
}

/// What one heartbeat found: the projects whose box is now stopped, and those about to be.
struct BoxReport: Equatable, Sendable {
    var stopped: [String: BoxStop] = [:]
    var warnings: [String: BoxWarning] = [:]
    /// Today's limit is near, for all boxes together.
    var limit: LimitAhead?
}

/// How far today's limit is off if the boxes that run now keep running.
struct LimitAhead: Equatable, Sendable {
    /// Far enough ahead to finish something, or to raise the limit; and once more near the end.
    static let stages: [TimeInterval] = [3600, 600]

    var minutesLeft: Int
    var spent: Double
    var limit: Double
    var boxes: Int
}

/// What a start is doing, for the panes that wait for it.
enum BoxProgress: Equatable, Sendable {
    case step(String)
    case note(String)
}

struct BoxWarning: Equatable, Sendable {
    var reason: BoxStop
    var minutesLeft: Int
}

/// The numbers a box lives by. Read on every heartbeat, so a changed setting counts at once.
struct BoxLimits: Equatable, Sendable {
    var idleMinutes = 20
    var silentMinutes = 60
    var dailyDollars = 1.0
    /// The machine the user chose, by project key: it sets what a box costs, so it belongs here.
    var sizes: [String: BoxSize] = [:]
    /// What the user allowed for cloud helpers, by project key, below today's limit.
    var caps: [String: SpendCap] = [:]

    static var current: BoxLimits {
        BoxLimits(idleMinutes: CloudSettings.idleMinutes, silentMinutes: CloudSettings.silentMinutes, dailyDollars: CloudSettings.todaysDollars,
                  sizes: CloudSettings.boxSizes, caps: SwarmCaps.current)
    }
}

/// A project's boxes, each by its own key: resumes or creates one on demand, keeps it alive while its
/// agents work, and stops it when they don't, when they go silent, or when the day's limit is reached. Every
/// decision to stop is taken from Tako's own clock and ledger, never from an answer of boat's,
/// and boat is never asked for more time than today's limit has left.
actor BoxManager {
    static let labelKey = "tako-project"
    /// Which Mac (and Tako home) made the box: others on the same boat account are left alone.
    static let macKey = "tako-mac"
    /// boat's trial caps auto-stop at 2 h.
    static let maxTTL = 7200
    static let minTTL = 300
    /// boat keeps a stopped box's disk at least this long.
    static let diskKeptDays = 14
    /// How long a box outlives its last pane.
    static let noPaneGrace: TimeInterval = 120
    /// Give reconnect and the next pane poll one heartbeat plus two polls.
    static let wakeGrace: TimeInterval = 90
    /// A heartbeat can already be waiting on boat when the Mac wakes. Publish the
    /// wake synchronously so that heartbeat sees it too, before deciding to stop.
    private nonisolated let lastWake = OSAllocatedUnfairLock(initialState: Date.distantPast)
    nonisolated func didWake(at date: Date) { lastWake.withLock { $0 = date } }
    static let sweepEvery: TimeInterval = 600
    /// Today's limit stops boxes a minute early: the next heartbeat would be past it.
    static let limitMargin: TimeInterval = 60
    /// How long a box that answered over its link counts as up without asking boat: two polls.
    static let seenUpFor: TimeInterval = 30

    private let provider: BoxProvider
    private let storeURL: URL
    private let ledgerURL: URL
    private let knownHostsURL: URL
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Double) async -> Void
    /// Counts the seconds a start waits for boat's numbers.
    private let lookPause: @Sendable (Double) async -> Void
    /// Counts the seconds a question about a price that isn't known stays up, and those between two tries to learn it.
    private let questionPause: @Sendable (Double) async -> Void
    private let limits: @Sendable () -> BoxLimits
    private let publicKey: @Sendable () -> String?
    private let upTimeout: TimeInterval
    /// Told, by project key, what a start is doing.
    private let tell: @Sendable (String, BoxProgress) -> Void
    /// Whether whoever asked for a start under that id is still there.
    private let isWanted: @Sendable (UUID) async -> Bool
    /// Asks the user whether a start may cost extra. Nil: nobody is there who could say so.
    private let mayPay: @Sendable (CloudProject, ExtraStartOffer) async -> Bool?
    let macID: String

    private var records: [String: BoxRecord]
    private(set) var ledger: BoxLedger
    /// Files Tako can't read. It starts nothing then: it could no longer say which boxes are its
    /// own, or what they have cost.
    private var unreadable: String?
    private var inFlight: [String: Task<BoxInfo, Error>] = [:]
    /// Who asked for the starts under way, by box key, and how often. Nil: someone without an id.
    private var askers: [String: [UUID?: Int]] = [:]
    /// The way to each box, by its id: signing in again changes nothing until the box restarts.
    private var reaching: [String: Task<BoxEndpoint, Error>] = [:]
    private var reached: [String: (box: BoxInfo, endpoint: BoxEndpoint)] = [:]
    /// Boxes as boat last described them, by project key, and when each last answered for itself.
    private var lastUp: [String: BoxInfo] = [:]
    private var seenUp: [String: Date] = [:]
    /// The prepared box is being made, in the background: nobody waits for it.
    private(set) var isPreparing = false
    /// Boxes copied from it that haven't come up yet.
    private var copies: Set<String> = []
    /// What the last start of each project found, for the timings.
    private var kinds: [String: StartKind] = [:]
    private var stopping: [String: Task<Bool, Never>] = [:]
    /// Takes the user's sign-ins off a box; answers within seconds, whatever the box does.
    private let beforeStop: @Sendable (String) async -> Bool
    /// Looks for everything on a running box that exists nowhere else.
    private let search: @Sendable (String) async -> BoxWork?
    /// Boxes Tako brought up and has not seen stop, by project key.
    private(set) var running: Set<String> = []
    private var lastActive: [String: Date] = [:]
    private var lastExtended: [String: Date] = [:]
    private var paneless: [String: Date] = [:]
    /// The last thing each project was warned of, so it is said once.
    private var warned: [String: BoxStop] = [:]
    /// How far ahead today's limit was last warned of, and which limit that was.
    private var limitSaid: (stage: Int, limit: Double) = (0, 0)
    /// Projects whose box got less time than asked, because of today's limit.
    private var cut: Set<String> = []
    private var lastSweep = Date.distantPast
    /// Starts sent to boat and not answered yet, and all that were sent.
    private var startsUnderWay = 0
    private var startsSent = 0
    /// boat's numbers, asked for while the box is looked up, by box key.
    private var looks: [String: AccountLook] = [:]
    /// The newest numbers boat has given.
    private var lastLook: AccountLook?
    /// The question about an unknown price that is on screen. All starts that need its yes wait for it.
    private var question: PriceQuestion?
    /// When the user last agreed to starts whose price boat hasn't said. Over with boat's next answer.
    private var blindYes: Date?
    /// Starts sent without a known price, until boat has said what they cost.
    private var unpriced: [Start] = []
    /// Asks boat again for a price that is owed.
    private var learning: Task<Void, Never>?

    init(provider: BoxProvider, directory: URL,
         now: @escaping @Sendable () -> Date = { Date() },
         pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         lookPause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         questionPause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         limits: @escaping @Sendable () -> BoxLimits = { .current },
         publicKey: @escaping @Sendable () -> String? = { BoxSSHKey().publicKey },
         upTimeout: TimeInterval = 300, macID: String = CloudSettings.macID,
         isWanted: @escaping @Sendable (UUID) async -> Bool = { _ in true },
         mayPay: @escaping @Sendable (CloudProject, ExtraStartOffer) async -> Bool? = { _, _ in nil },
         tell: @escaping @Sendable (String, BoxProgress) -> Void = { _, _ in },
         beforeStop: @escaping @Sendable (String) async -> Bool = { _ in false },
         search: @escaping @Sendable (String) async -> BoxWork? = { _ in nil }) {
        self.beforeStop = beforeStop
        self.search = search
        self.provider = provider
        self.storeURL = directory.appendingPathComponent(CloudFile.boxes)
        self.ledgerURL = directory.appendingPathComponent(CloudFile.usage)
        self.knownHostsURL = directory.appendingPathComponent("known_hosts")
        self.now = now
        self.pause = pause
        self.lookPause = lookPause
        self.questionPause = questionPause
        self.limits = limits
        self.publicKey = publicKey
        self.upTimeout = upTimeout
        self.macID = macID
        self.isWanted = isWanted
        self.mayPay = mayPay
        self.tell = tell
        var broken: [String] = []
        func load<T: Decodable>(_ url: URL, empty: T) -> T {
            do { return try CloudFile.read(url, empty: empty) } catch {
                NSLog("Tako cloud: can't read \(url.path): \(error)")
                broken.append(abbreviateHome(url.path))
                return empty
            }
        }
        let records = load(storeURL, empty: [String: BoxRecord]())
        let ledger = load(ledgerURL, empty: BoxLedger())
        self.records = records
        self.ledger = ledger
        self.unreadable = broken.isEmpty ? nil : broken.joined(separator: " and ")
        // Boxes an earlier Tako left running are watched from the start, panes or not.
        self.running = Set(records.filter { ledger.openRun($0.value.boxID, at: now()) != nil }.keys)
    }

    /// Whether the last run of Tako left boxes that may still cost money. Reads one small file.
    static func hasOpenRuns(in directory: URL, now: Date = Date()) -> Bool {
        (try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger()))?.hasOpenRun(at: now) ?? true
    }

    var ttlSeconds: Int { max(Self.minTTL, min(Self.maxTTL, limits().idleMinutes * 60)) }

    private var retry: BoxRetry { BoxRetry(pause: pause) }
    /// The same, with its waits said in the panes that wait for this project's box.
    private func retry(for key: String) -> BoxRetry { BoxRetry(pause: pause, onWait: { [tell] in tell(key, .step($0)) }) }

    func record(for project: CloudProject) -> BoxRecord? { records[project.key] }
    var allRecords: [String: BoxRecord] { records }

    /// Every box Tako has or is starting, by key, for choosing where an agent goes.
    var machines: [String: BoxMachine] {
        let starting = inFlight.keys.filter { $0.hasSuffix("+start") }.map { String($0.dropLast("+start".count)) }
        let keys = Set(records.keys).union(running).union(starting)
        return Dictionary(uniqueKeysWithValues: keys.map { key in
            let record = records[key], last = ledger.runs.last { $0.box == record?.boxID }?.multiplier
            // A size chosen while the box runs counts from its next start.
            let chosen = running.contains(key) ? nil : limits().sizes[CloudProject.projectKey(of: key)]?.multiplier
            return (key, BoxMachine(id: record?.boxID, runs: (running.contains(key) && stopping[key] == nil) || starting.contains(key),
                                    isGone: record?.expired == true,
                                    multiplier: chosen ?? last ?? 1))
        })
    }

    func markBootstrapped(_ project: CloudProject, version: Int) {
        guard var record = records[project.key] else { return }
        record.bootstrapVersion = version
        records[project.key] = record
        saveRecords()
    }

    func note(_ work: BoxWork, project key: String) {
        guard records[key] != nil else { return }
        // A poll that was on its way when the box stopped knows less than the search before the stop.
        if work.isPartial == true, stopping[key] != nil || !running.contains(key) { return }
        records[key]?.work = work
        saveRecords()
    }

    func endLater(_ session: String, project: CloudProject) {
        guard let known = records[project.key] else { return }
        // Read first: reading `records` inside its own change ends the app (exclusive access).
        records[project.key]?.ended = (known.ended ?? []).filter { $0 != session } + [session]
        saveRecords()
    }

    func ended(_ sessions: [String], project: CloudProject) {
        guard let left = records[project.key]?.ended?.filter({ !sessions.contains($0) }) else { return }
        records[project.key]?.ended = left.isEmpty ? nil : left
        saveRecords()
    }

    // MARK: - Starting

    /// What a pane may ask for.
    enum Ask: Sendable {
        /// Reach a box that runs. Nothing automatic ever asks for more.
        case attach
        /// The user asked for the agent: a stopped box may be resumed, a missing one created.
        case start
        /// The user was told the old box is gone with its files, and wants a new one.
        case replace

        var mayStart: Bool { self != .attach }
    }

    /// Returns how to reach the project's box: `up`, then `reach`.
    func ensureRunning(_ project: CloudProject, _ ask: Ask, by asker: UUID? = nil, fresh: Bool = false) async throws -> BoxEndpoint {
        try await reach(try await up(project, ask, by: asker, fresh: fresh), fresh: fresh)
    }

    /// The project's box, running. Asked only to attach, a stopped or missing box throws
    /// `BoxError.stopped`. Concurrent calls of one kind share an attempt, and a box that has just
    /// answered over its link isn't asked about again. `fresh`: what Tako knew has failed someone,
    /// so ask boat. `asker`: whose start it is. A box is started only while one of those who asked
    /// for that is still there (`isWanted`); one that gives no id always is.
    func up(_ project: CloudProject, _ ask: Ask, by asker: UUID? = nil, fresh: Bool = false) async throws -> BoxInfo {
        if !fresh, let box = warm(project.key) {
            lastActive[project.key] = now()
            kinds[project.key] = .running
            return box
        }
        // Someone who may start it is doing so: joining that costs nothing more.
        guard ask.mayStart else {
            do {
                return try await (inFlight[project.key + "+start"] ?? attempt(project, ask, as: project.key)).value
            } catch is StartAbandoned { throw BoxError.stopped }
        }
        askers[project.key, default: [:]][asker, default: 0] += 1
        defer {
            let left = (askers[project.key]?[asker] ?? 1) - 1
            askers[project.key]?[asker] = left > 0 ? left : nil
        }
        while true {
            do {
                return try await attempt(project, ask, as: project.key + "+start").value
            } catch is StartAbandoned {
                // Given up just before this one joined it.
                if let asker, await !isWanted(asker) { throw StartAbandoned() }
            }
        }
    }

    /// The attempt under way, or a new one. It takes itself off the list before anyone hears how it
    /// ended, so nobody joins one that is over.
    private func attempt(_ project: CloudProject, _ ask: Ask, as name: String) -> Task<BoxInfo, Error> {
        if let task = inFlight[name] { return task }
        let task = Task {
            defer { self.inFlight[name] = nil }
            return try await self.bringUp(project, ask)
        }
        inFlight[name] = task
        return task
    }

    /// Before each step towards a start: it ends when everyone who asked for it has gone. An open
    /// pane of the same box that asked for nothing doesn't keep it.
    private func checkWanted(_ key: String) async throws {
        // The base box is nobody's.
        guard let asking = askers[key]?.keys, !asking.isEmpty else { return }
        for asker in Array(asking) {
            guard let asker else { return }
            if await isWanted(asker) { return }
        }
        throw StartAbandoned()
    }

    func startKind(_ project: CloudProject) -> StartKind { kinds[project.key] ?? .running }

    /// The box answered over its link: it is up, whatever boat would say.
    func noteUp(_ box: String) { seenUp[box] = now() }

    private func warm(_ key: String) -> BoxInfo? {
        guard unreadable == nil, running.contains(key), !isStarting(key), stopping[key] == nil, let box = lastUp[key], records[key]?.boxID == box.id,
              let seen = seenUp[box.id], now().timeIntervalSince(seen) < Self.seenUpFor else { return nil }
        return box
    }

    /// Lets this Mac in and says how to connect. Asked once per box and start: the host key and the
    /// addresses change only when it restarts.
    func reach(_ box: BoxInfo, fresh: Bool = false) async throws -> BoxEndpoint {
        if !fresh, let known = reached[box.id], known.box.ip == box.ip, known.box.sshEndpoint == box.sshEndpoint { return known.endpoint }
        if let task = reaching[box.id] { return try await task.value }
        guard let key = publicKey() else { throw Self.noKey }
        let retry = box.labels[Self.labelKey].map { self.retry(for: $0) } ?? self.retry
        let task = Task { [provider] in
            let access = try await retry { try await provider.authorizeSSH(box.id, publicKey: key) }
            return try self.endpoint(box: box, access: access)
        }
        reaching[box.id] = task
        defer { reaching[box.id] = nil }
        let endpoint = try await task.value
        reached[box.id] = (box, endpoint)
        return endpoint
    }

    private static var noKey: BoxError {
        .command("No SSH key pair at \(abbreviateHome(CloudTransport.keyPath)): Tako connects to boxes with it. " + CloudSettings.setupHint)
    }

    private func isStarting(_ key: String) -> Bool {
        inFlight[key] != nil || inFlight[key + "+start"] != nil || (isPreparing && key == GoldenBox.project.key)
    }

    private func bringUp(_ project: CloudProject, _ ask: Ask) async throws -> BoxInfo {
        // Before anything that could cost money: without the key the box would be unreachable.
        guard publicKey() != nil else { throw Self.noKey }
        if let unreadable {
            throw BoxError.command("Tako can't read \(unreadable), so it can't tell its boxes or what they cost. Fix or delete the file and restart Tako")
        }
        // An idle stop already on its way must finish: a box told to stop is not one to attach to.
        _ = await stopping[project.key]?.value
        kinds[project.key] = .running
        // Read beside the look for the box, so that a start doesn't wait for it.
        if ask.mayStart { looks[project.key] = look() }
        defer { looks[project.key] = nil }
        var info = try await existingBox(for: project, ask)
        if info == nil {
            guard ask.mayStart else { throw BoxError.stopped }
            do {
                info = try await paced(project) { try await self.create(for: project) }
            } catch is CopyGivenUp {
                // Another start, with a look of its own at what it costs.
                info = try await paced(project) { try await self.create(for: project, copying: false) }
            }
        }
        guard let found = info else { throw BoxError.badResponse("no box") }
        let box = try await settle(found, project: project, ask)
        lastUp[project.key] = box
        return box
    }

    /// Takes the box as the project's and waits for it. A copy of the prepared box that doesn't
    /// come up is given up for a new one, once.
    private func settle(_ found: BoxInfo, project: CloudProject, _ ask: Ask) async throws -> BoxInfo {
        if records[project.key]?.boxID != found.id {
            records[project.key] = BoxRecord(boxID: found.id, bootstrapVersion: nil)
            saveRecords()
        }
        lastActive[project.key] = now()
        do {
            let box = try await waitUntilUp(found, project: project, ask)
            copies.remove(found.id)
            lastActive[project.key] = now()
            return box
        } catch let error as BoxError where copies.remove(found.id) != nil && Self.isAboutTheCopy(error) {
            giveUpCopying(project, error)
            // If this fails the sweep tries again: no project uses the box any longer.
            await stopStray(found)
            return try await settle(try await paced(project) { try await self.create(for: project, copying: false) }, project: project, ask)
        }
    }

    /// The recorded box, or one of this Mac's carrying the project's label (Tako's record was lost).
    private func existingBox(for project: CloudProject, _ ask: Ask) async throws -> BoxInfo? {
        var gone: String?
        if let record = records[project.key] {
            let info = try await lookUp(record.boxID)
            let reason: String
            if record.expired == true {
                reason = Self.expired
            } else if let info {
                guard let lost = Self.lossReason(info, macID: macID) else { return info }
                reason = lost
            } else {
                reason = "boat no longer has it"
            }
            // A box that was never set up held nothing: replacing it loses nothing.
            if record.bootstrapVersion != nil, ask != .replace { throw BoxError.lost(Self.lossMessage(record, reason: reason)) }
            gone = record.boxID
            close(record.boxID)
            running.remove(project.key)
            records[project.key] = nil
            saveRecords()
        }
        let found = try await retry(for: project.key)({ [provider] in try await provider.list(label: Self.labelKey, value: project.key) })
        // One that runs already comes first, so a duplicate is never started beside it.
        let usable = found.filter { $0.id != gone && $0.labels[Self.macKey] == macID && Self.lossReason($0, macID: macID) == nil }
            .min { (Self.rank($0.state), $0.id) < (Self.rank($1.state), $1.id) }
        // The box of a create whose answer was lost: that request is settled.
        if let usable, let pending = ledger.creating.removeValue(forKey: project.key) {
            ledger.rename(pending.request.idempotencyKey, to: usable.id)
            saveLedger()
        }
        return usable
    }

    private func lookUp(_ id: String) async throws -> BoxInfo? {
        do {
            return try await retry { [provider] in try await provider.info(id) }
        } catch let error as BoxError where error.isNotFound {
            return nil
        }
    }

    private static func rank(_ state: BoxState) -> Int { state.isUp ? 0 : state.isStarting ? 1 : 2 }

    private static let expired = "it was stopped for so long that boat deleted its disk"

    /// Why a box can't be used again, or nil when it can.
    private static func lossReason(_ info: BoxInfo, macID: String) -> String? {
        if info.state == .cancelled { return "boat cancelled it" }
        if info.dataExpiredAt != nil { return expired }
        if let mac = info.labels[macKey], mac != macID { return "it belongs to another Mac" }
        return nil
    }

    private static func lossMessage(_ record: BoxRecord, reason: String) -> String {
        let work: String
        if let seen = record.work, seen.isUnread == true {
            work = "Tako couldn't look at everything on it\(seen.seen.isEmpty ? "" : ", and saw \(seen.seen) that existed nowhere else"). Anything that was not pushed is gone with it."
        } else if let seen = record.work, !seen.isEmpty {
            work = "When Tako last looked, \(seen.summary) on it existed nowhere else."
        } else if let seen = record.work {
            work = seen.isPartial == true ? "When Tako last looked, everything it saw was pushed. It hadn't looked into folders of installed packages (node_modules and the like)."
                : "When Tako last looked, everything on it was pushed."
        } else {
            work = "Anything on it that was not pushed is gone with it."
        }
        return "This project's cloud box \(record.boxID) can't be used again: \(reason). \(work)"
    }

    /// Creates the project's box, as a copy of the prepared one where there is one. The request is
    /// written down first and repeated as it was until boat has given a clear answer, so a lost
    /// answer never leaves a second box running.
    private func create(for project: CloudProject, copying: Bool = true) async throws -> BoxInfo {
        var source: String?
        if copying, openRequest(project.key) == nil { source = preparedBox(for: project) }
        let pending = copying ? openRequest(project.key) : nil
        let size = pending == nil ? size(for: project) : pending?.request.size
        let ttl = try allowance(project.key, box: pending?.request.idempotencyKey, multiplier: size?.multiplier,
                                wanted: pending?.request.ttlSeconds ?? ttl(for: project.key))
        let request = pending?.request ?? BoxCreateRequest(
            name: project.boxName, ttlSeconds: ttl,
            labels: [Self.labelKey: project.key, Self.macKey: macID, "tako": "1"], size: size, forkOf: source)
        // A repeated request asks for the same time as before; there must still be room for it.
        guard ttl >= request.ttlSeconds else { throw BoxError.dailyLimit(spent: ledger.spentToday(now: now()), limit: limits().dailyDollars) }
        if ledger.openRun(request.idempotencyKey, at: now()) == nil { ledger.close(box: request.idempotencyKey, now: now()) }
        ledger.creating[project.key] = BoxLedger.Pending(request: request, at: pending?.at ?? now())
        try openRun(request.idempotencyKey, project: project.key, ttl: request.ttlSeconds, multiplier: size?.multiplier)
        let box: BoxInfo
        do {
            box = try await retry(for: project.key)({ [provider] in
                if let source = request.forkOf { return try await provider.fork(source, request) }
                return try await provider.create(request)
            })
        } catch {
            let uncertain = (error as? BoxError)?.isUncertain == true
            if !uncertain {
                ledger.creating[project.key] = nil
                ledger.runs.removeAll { $0.box == request.idempotencyKey }
                saveLedger()
            }
            guard request.forkOf != nil, let failure = error as? BoxError, Self.isAboutTheCopy(failure) else { throw Self.explained(error, size: request.size) }
            // The copy may exist all the same; then it is the project's box.
            if uncertain, let made = try await existingBox(for: project, .start) { return made }
            giveUpCopying(project, failure)
            // What the lost request may have cost stays counted, until its auto-stop.
            ledger.creating[project.key] = nil
            saveLedger()
            throw CopyGivenUp(isUncertain: uncertain)
        }
        ledger.creating[project.key] = nil
        ledger.rename(request.idempotencyKey, to: box.id)
        saveLedger()
        if request.forkOf != nil { copies.insert(box.id) }
        kinds[project.key] = request.forkOf == nil ? .created : .copied
        return box
    }

    /// A request boat hasn't clearly answered. It forgets a key after 24 hours.
    private func openRequest(_ key: String) -> BoxLedger.Pending? {
        ledger.creating[key].flatMap { now().timeIntervalSince($0.at) > 23 * 3600 ? nil : $0 }
    }

    /// Chosen per project, for all of its boxes.
    private func size(for project: CloudProject) -> BoxSize? { limits().sizes[CloudProject.projectKey(of: project.key)] }

    private func ttl(for key: String) -> Int { key == GoldenBox.project.key ? GoldenBox.ttlSeconds : ttlSeconds }

    /// boat's refusal of a size the user chose, with where to choose another.
    private static func explained(_ error: Error, size: BoxSize?) -> Error {
        guard let size, size != .standard, case BoxError.limit(let code, let message, let retryAfter) = error, retryAfter == nil else { return error }
        return BoxError.limit(code: code, message: "\(message) The project is set to a \(size.name) box; choose another size in the Run menu.", retryAfter: nil)
    }

    // MARK: - The prepared box

    /// The stopped box a new one is copied from, or nil to start from nothing. Never waits: while
    /// the prepared box is being made, others start without it.
    private func preparedBox(for project: CloudProject) -> String? {
        let golden = GoldenBox.project.key
        guard !isPreparing, project.key != golden, GoldenBox.use(records, now: now()) == .copy else { return nil }
        return records[golden]?.boxID
    }

    /// Makes or refreshes the prepared box when that is due. Called once a start is over whose
    /// question named it and its cost (`GoldenBox.offer`), and by nothing else. One at a time.
    func prepareBase() async {
        let golden = GoldenBox.project
        guard !isPreparing, unreadable == nil, GoldenBox.use(records, now: now()) == .prepare,
              // The projects' own boxes come first when today's limit is nearly used.
              ledger.secondsLeft(for: nil, limit: limits().dailyDollars, now: now()) >= Double(GoldenBox.ttlSeconds + ttlSeconds) else { return }
        isPreparing = true
        defer { isPreparing = false }
        // Until it is finished it isn't one to copy, also for the next launch if Tako ends here.
        records[golden.key]?.golden = nil
        saveRecords()
        do {
            let box = try await bringUp(golden, .start)
            try await fillGolden(box.id)
            guard await stop(golden.key, box: box.id) else { throw BoxError.timedOut("the base box to stop") }
            try await waitUntilStopped(box.id)
            records[golden.key]?.golden = GoldenBox.State(tools: GoldenBox.tools)
            saveRecords()
        } catch {
            NSLog("Tako cloud: the base box couldn't be prepared: \(error)")
            if let id = records[golden.key]?.boxID, running.contains(golden.key) { _ = await stop(golden.key, box: id) }
            if case BoxError.command(let reason) = error { markUnfit(reason) }
        }
    }

    /// What every project needs, and then a look that nothing else is there.
    private func fillGolden(_ id: String) async throws {
        let files = RemoteAgentConfig(port: ControlLink.boxPort, home: BoxStart.home).files()
        let setup = BoxSetup(provider: provider, boxID: id, pause: pause, limit: Double(GoldenBox.ttlSeconds) / 2)
        _ = try await setup.run(GoldenBox.install(files: files), env: [:], stdin: "", isSetUp: false)
        let scrubbed = try await retry { [provider] in try await provider.run(id, command: GoldenBox.scrub, env: [:], stdin: nil, timeoutSeconds: 120) }
        guard scrubbed.succeeded else { throw BoxError.command("it couldn't be cleaned: " + scrubbed.stderr.trimmingCharacters(in: .whitespacesAndNewlines).suffix(200)) }
        let look = try await retry { [provider] in try await provider.run(id, command: GoldenBox.check, env: [:], stdin: nil, timeoutSeconds: 120) }
        if let problem = GoldenBox.problem(in: look) { throw BoxError.command(problem) }
    }

    /// Only a box that has stopped has everything on its disk.
    private func waitUntilStopped(_ id: String) async throws {
        for _ in 0..<90 {
            if try await retry({ [provider] in try await provider.info(id) }).state == .archived { return }
            await pause(1)
        }
        throw BoxError.timedOut("the base box to stop")
    }

    private func markUnfit(_ reason: String) {
        records[GoldenBox.project.key]?.golden = GoldenBox.State(tools: GoldenBox.tools, unfit: reason, since: now())
        saveRecords()
    }

    /// Whether another try without the prepared box could go better. Without boat, or with a limit
    /// reached, it couldn't.
    private static func isAboutTheCopy(_ error: BoxError) -> Bool {
        switch error {
        case .transport, .noAPIKey, .unauthorized, .limit, .startRate, .dailyLimit, .extraStart, .unpricedStart, .stopped: return false
        default: return true
        }
    }

    private func giveUpCopying(_ project: CloudProject, _ error: BoxError) {
        if error.isNotFound || Self.isExpired(error) {
            records[GoldenBox.project.key]?.expired = true
            saveRecords()
        } else {
            markUnfit("\(error)")
        }
        tell(project.key, .note("The prepared box couldn't be copied (\(error)), so this box is set up from scratch."))
    }

    private static func isExpired(_ error: Error) -> Bool {
        if case BoxError.conflict("snapshot_data_expired", _) = error { return true } else { return false }
    }

    // MARK: - Up

    /// Close together at first, when a box that is nearly there costs a second for every look too
    /// late, then once a second and at last every two.
    static func wait(after waited: Double) -> Double { waited < 1 ? 0.25 : waited < 4 ? 0.5 : waited < 30 ? 1 : 2 }

    /// Polls until the box accepts SSH, resuming it once if it is stopped and the user asked.
    private func waitUntilUp(_ start: BoxInfo, project: CloudProject, _ ask: Ask) async throws -> BoxInfo {
        var box = start
        var resumedAfter: Double?
        var waited = 0.0
        var deadline = now().addingTimeInterval(upTimeout)
        while !box.state.isUp {
            if let reason = Self.lossReason(box, macID: macID) {
                throw BoxError.command("Box \(box.id) didn't start: \(reason)" + (box.failure.map { " (\($0))" } ?? ""))
            }
            if box.state.isStopped && !ask.mayStart { throw BoxError.stopped }
            if box.state.isStopped, resumedAfter == nil {
                try await paced(project) { [box] in try await self.resume(box, project: project) }
                deadline = now().addingTimeInterval(upTimeout)
                resumedAfter = waited
            } else if box.state == .error, let since = resumedAfter, waited - since >= 10 {
                // boat has had time to move on from the old error, so this is a new one.
                close(box.id)
                throw BoxError.command("boat couldn't start box \(box.id): \(box.failure ?? "it gave no reason")")
            }
            // Paid for from here on, reachable or not, so it is watched from here on.
            if box.state.isStarting { try watch(box, project: project.key) }
            guard waited < upTimeout, now() < deadline else {
                throw BoxError.timedOut("box \(box.id) to start (state \(box.state.rawValue)). Tako stops it if it comes up unused")
            }
            let wait = Self.wait(after: waited)
            await pause(wait)
            waited += wait
            box = try await retry(for: project.key)({ [provider, id = box.id] in try await provider.info(id) })
        }
        try watch(box, project: project.key)
        return box
    }

    private func resume(_ box: BoxInfo, project: CloudProject) async throws {
        ledger.close(box: box.id, now: now())
        let chosen = size(for: project)
        let size = chosen == box.size ? nil : chosen
        let multiplier = chosen?.multiplier ?? box.billingMultiplier
        let ttl = try allowance(project.key, box: box.id, multiplier: multiplier, wanted: ttl(for: project.key))
        let opened = now()
        try openRun(box.id, project: project.key, ttl: ttl, multiplier: multiplier)
        running.insert(project.key)
        kinds[project.key] = .resumed
        forgetAddress(box.id)
        let stoppedAt = records[project.key]?.stoppedAt
        records[project.key]?.stoppedAt = nil
        saveRecords()
        do {
            try await retry(for: project.key)({ [provider] in
                do {
                    try await provider.resume(box.id, ttlSeconds: ttl, size: size)
                } catch BoxError.conflict(let code, _) where code == "sandbox_resuming" {
                    // Already on its way; keep polling.
                }
            })
        } catch {
            if (error as? BoxError)?.isUncertain != true {
                ledger.cancel(box: box.id, openedAt: opened)
                running.remove(project.key)
                saveLedger()
                records[project.key]?.stoppedAt = stoppedAt
                saveRecords()
            }
            if Self.isExpired(error), let record = records[project.key] {
                records[project.key]?.expired = true
                saveRecords()
                throw BoxError.lost(Self.lossMessage(record, reason: Self.expired))
            }
            throw Self.explained(error, size: size)
        }
    }

    private func forgetAddress(_ box: String) {
        reached[box] = nil
        seenUp[box] = nil
    }

    /// Notes a box that runs, whoever started it, so it is stopped and paid for by the same rules.
    private func watch(_ box: BoxInfo, project key: String) throws {
        if records[key]?.credentialsCleared != nil {
            records[key]?.credentialsCleared = nil
            saveRecords()
        }
        running.insert(key)
        if lastActive[key] == nil { lastActive[key] = now() }
        let known = ledger.openRun(box.id, at: now())
        let until = box.archiveAfter ?? known?.deadline ?? now().addingTimeInterval(TimeInterval(box.ttlSeconds ?? ttlSeconds))
        if known?.deadline == until, box.billingMultiplier == nil || known?.multiplier == box.billingMultiplier { return }
        ledger.open(box: box.id, project: key, until: until, multiplier: box.billingMultiplier, now: now())
        try persistLedger()
    }

    // MARK: - boat's limit on starts

    /// Longer than this nobody sits in front of a pane, and the hour's and day's limits take longer.
    static let longestPace = 180

    /// Between two looks at a minute that is used up.
    static let minuteStep = 10

    /// The prepared box couldn't be copied, so the project's box is made from nothing.
    private struct CopyGivenUp: Error { var isUncertain: Bool }

    /// Seconds from asking for boat's numbers to going on without them: few when that needs no
    /// question, because boat's last answer left clear room or the user has agreed already.
    static let shortLook = 2.0
    static let longLook = 10.0
    /// How long an answer can show clear room.
    static let roomLasts: TimeInterval = 600
    /// How long a yes to a price boat hasn't said covers other starts.
    static let blindYesLasts: TimeInterval = 600
    /// How long the question about such a price stays up.
    static let questionLasts = 540.0
    /// Between two tries to learn a price, and how long after a start boat's counts can still tell it.
    static let priceStep = 15.0
    static let priceLasts: TimeInterval = 3600

    /// One question for boat's numbers, and which of Tako's own starts the answer may not count.
    private final class AccountLook {
        let at: Date
        let underWay: Int
        let sent: Int
        /// Starts boat had surely counted when it was asked, whose price it still owes.
        let counted: [Start]
        var asking: Task<Void, Never>?
        var isAnswered = false
        /// The key can't read them.
        var isUnreadable = false
        /// Nil also when they can't be read.
        var account: BoxAccountLimits?
        /// The start that didn't wait for the answer.
        var late: Start?

        init(at: Date, underWay: Int, sent: Int, counted: [Start]) {
            (self.at, self.underWay, self.sent, self.counted) = (at, underWay, sent, counted)
        }

        var hasFailed: Bool { isAnswered && account == nil && !isUnreadable }
    }

    /// A start that was sent to boat, and what it cost extra.
    private final class Start {
        let key: String
        let at: Date
        /// Its place among all that were sent.
        let order: Int
        var extra: ExtraStart?
        /// boat has answered it, or never will.
        var isOver = false
        /// Without a known price: the most it can be, when the user agreed to that. Nil: there was clear room.
        var agreed: Double?
        /// The look it didn't wait for brings no price: only boat's counts can tell.
        var needsCounts = false

        init(key: String, at: Date, order: Int, extra: ExtraStart?) { (self.key, self.at, self.order, self.extra) = (key, at, order, extra) }
    }

    /// A question about a price nobody knows, and the starts that wait for its answer.
    private final class PriceQuestion {
        enum Reply {
            case yes
            case refused(StartRefusal)
            /// boat has answered meanwhile.
            case known(AccountLook)
        }

        let gap: PriceGap
        /// The box it was asked for.
        let key: String
        var asking: Task<Void, Never>?
        var limit: Task<Void, Never>?
        var reply: Reply?
        var waiting: [CheckedContinuation<Reply, Never>] = []

        init(gap: PriceGap, key: String) { (self.gap, self.key) = (gap, key) }
    }

    /// What becomes of a start without a price: it goes, or these numbers are looked at.
    private enum Unpriced {
        case goes(Start)
        case look(AccountLook)
    }

    /// How long one start has waited, and the extra price the user agreed to for it.
    private struct Pace {
        var waited = 0
        var agreed = 0.0
        /// The most it may cost, agreed to before boat had said the price.
        var blind = 0.0
    }

    /// Every create, copy and resume goes through here. Waits as long as boat says when it refuses
    /// a start because there were too many, and says so in the panes. A refused start costs nothing
    /// and isn't on the ledger while it waits.
    private func paced<T: Sendable>(_ project: CloudProject, _ start: () async throws -> T) async throws -> T {
        var pace = Pace()
        while true {
            let sent: Start
            (sent, pace) = try await admit(project, pace)
            do {
                let started = try await start()
                startsUnderWay -= 1
                sent.isOver = true
                return started
            } catch {
                startsUnderWay -= 1
                sent.isOver = true
                // One that may have reached boat stays paid for.
                if (error as? BoxError)?.isUncertain == false || (error as? CopyGivenUp)?.isUncertain == false {
                    startsSent -= 1
                    unpriced.removeAll { $0 === sent }
                    if let extra = sent.extra {
                        ledger.extraStarts?.removeAll { $0.id == extra.id }
                        saveLedger()
                    }
                }
                guard case BoxError.startRate(_, _, let after) = error else { throw error }
                try await wait(after, project, &pace, for: error)
            }
        }
    }

    /// Returns once the next start is included in boat's plan, or the user agreed to its price, or
    /// to not knowing it, and what is known of it is written down. It then counts as under way.
    private func admit(_ project: CloudProject, _ before: Pace) async throws -> (Start, Pace) {
        var pace = before
        var kept: AccountLook?
        while true {
            try await checkWanted(project.key)
            let seen: AccountLook
            if let kept { seen = kept } else { seen = try await numbers(for: project.key) }
            kept = nil
            // From here to the end of a branch that goes ahead nothing else runs in between.
            let account = seen.account
            // A price the user has agreed to stands when boat doesn't say it again.
            guard let next = account?.nextStart(taken: taken(since: seen)) ?? (pace.agreed > 0 ? .costs(pace.agreed) : nil) else {
                switch try await withoutPrice(project, seen, &pace) {
                case .goes(let start): return (start, pace)
                case .look(let look): kept = look
                }
                continue
            }
            switch next {
            case .go:
                return (goAhead(project.key), pace)
            case .lookAgain:
                try await wait(1, project, &pace, for: BoxError.startRate(limit: nil, window: nil, retryAfter: 1), isQuiet: true)
            case .waitAMinute:
                let full = BoxError.startRate(limit: account?.minute.limit, window: "minute", retryAfter: Self.minuteStep)
                try await wait(Self.minuteStep, project, &pace, for: full)
            case .costs(let dollars):
                if isPaid(project.key) { return (goAhead(project.key), pace) }
                let reason = account?.usedUp ?? "", limit = limits().dailyDollars, spent = ledger.spentToday(now: now())
                guard project.key != GoldenBox.project.key else { throw BoxError.extraStart(dollars: dollars, reason: reason, declined: false) }
                // Not a question whose yes would then be refused.
                try checkRoom(for: dollars, project)
                if dollars <= max(pace.agreed, pace.blind) + 0.0001 {
                    let extra = ExtraStart(key: project.key, at: now(), dollars: dollars)
                    ledger.extraStarts = (ledger.extraStarts ?? []) + [extra]
                    do { try persistLedger() } catch {
                        ledger.extraStarts?.removeAll { $0.id == extra.id }
                        throw error
                    }
                    return (goAhead(project.key, extra), pace)
                }
                let answer = await mayPay(project, ExtraStartOffer(dollars: dollars, reason: reason, spent: spent, limit: limit))
                guard answer == true else { throw BoxError.extraStart(dollars: dollars, reason: reason, declined: answer == false) }
                // The question may have been open for long: the price is looked at once more.
                pace.agreed = dollars
            }
        }
    }

    /// boat has given no price. The start goes when there was clear room, or the user agrees to not
    /// knowing it; what it cost is then learnt later.
    private func withoutPrice(_ project: CloudProject, _ seen: AccountLook, _ pace: inout Pace) async throws -> Unpriced {
        let gap: PriceGap = seen.isUnreadable ? .unreadable : .noAnswer
        let dollars = lastLook?.account?.highestStartDollars ?? ExtraStartOffer.highestDollars
        // Nobody waits for the base box, so it is never the start that may cost.
        guard project.key != GoldenBox.project.key else { throw BoxError.unpricedStart(dollars: dollars, gap: gap, .nobody) }
        // One that was agreed to already, and is only sent again.
        if isPaid(project.key) { return .goes(goAhead(project.key)) }
        switch gap {
        case .unreadable:
            if pace.blind > 0 || coversToday(ledger.unpricedYes) { return .goes(goAhead(project.key)) }
            // Its price is never known, so today's limit can't hold a place for it.
            try checkRoom(for: 0, project)
        case .noAnswer:
            if hasClearRoom { return .goes(goAheadUnpriced(project.key, seen, agreed: nil)) }
            try checkRoom(for: dollars, project)
            if pace.blind > 0 || isBlindYesGood { return .goes(goAheadUnpriced(project.key, seen, agreed: dollars)) }
        }
        let offer = ExtraStartOffer(dollars: dollars, reason: "", spent: ledger.spentToday(now: now()), limit: limits().dailyDollars, gap: gap)
        let (reply, isOwn) = await ask(project, offer)
        switch reply {
        case .yes:
            pace.blind = dollars
            return .look(seen)
        case .known(let look): return .look(look)
        // Nobody could be asked for the other start. This one may have somebody.
        case .refused(.nobody) where !isOwn: return .look(seen)
        case .refused(let why): throw BoxError.unpricedStart(dollars: dollars, gap: gap, why)
        }
    }

    private var hasClearRoom: Bool {
        guard let lastLook, now().timeIntervalSince(lastLook.at) < Self.roomLasts else { return false }
        return lastLook.account?.hasClearRoom(taken: taken(since: lastLook)) == true
    }

    private var isBlindYesGood: Bool { blindYes.map { now().timeIntervalSince($0) < Self.blindYesLasts } ?? false }
    private func coversToday(_ yes: Date?) -> Bool { yes.map { Calendar.current.isDate($0, inSameDayAs: now()) } ?? false }

    /// Whether today's limit has room for the box and `dollars` more, beside what boat may still
    /// say about starts the user agreed to.
    private func checkRoom(for dollars: Double, _ project: CloudProject) throws {
        let limit = limits().dailyDollars, owed = unpriced.reduce(0) { $0 + ($1.agreed ?? 0) }
        let left = ledger.secondsLeft(for: records[project.key]?.boxID, multiplier: size(for: project)?.multiplier, limit: limit - dollars - owed, now: now())
        guard left >= Double(Self.minTTL) else { throw BoxError.dailyLimit(spent: ledger.spentToday(now: now()), limit: limit) }
    }

    private func goAhead(_ key: String, _ extra: ExtraStart? = nil) -> Start {
        startsUnderWay += 1
        startsSent += 1
        return Start(key: key, at: now(), order: startsSent, extra: extra)
    }

    private func goAheadUnpriced(_ key: String, _ look: AccountLook, agreed: Double?) -> Start {
        NSLog("Tako cloud: a box starts before boat has said what the start costs")
        let start = goAhead(key)
        start.agreed = agreed
        start.needsCounts = look.isAnswered
        unpriced.append(start)
        look.late = start
        learn()
        return start
    }

    private func taken(since look: AccountLook) -> Int { look.underWay + startsSent - look.sent }

    /// boat's numbers, or a look without an answer when they take too long. An error is asked about
    /// once more in the same time.
    private func numbers(for key: String) async throws -> AccountLook {
        var seen = looks.removeValue(forKey: key) ?? look()
        // An old answer is asked for again; an old question isn't.
        if seen.isAnswered, now().timeIntervalSince(seen.at) > Self.longLook { seen = look() }
        let since = seen.at
        try await answer(to: seen, since: since, for: key)
        guard seen.hasFailed else { return seen }
        seen = look()
        try await answer(to: seen, since: since, for: key)
        return seen
    }

    /// Waits for boat's numbers, counted from when they were first asked for. Whether the wait is
    /// a short one is looked at again when that is over: other starts may have used up the room.
    private func answer(to look: AccountLook, since: Date, for key: String) async throws {
        var waited = now().timeIntervalSince(since)
        while !look.isAnswered, let asking = look.asking {
            let isShort = key != GoldenBox.project.key && (hasClearRoom || isBlindYesGood)
            let longest = isShort ? Self.shortLook : Self.longLook
            guard waited < longest else { return }
            _ = await Patience.value(of: asking, orAfter: { [lookPause, waited] in await lookPause(longest - waited) })
            waited = longest
            try await checkWanted(key)
        }
    }

    private func look() -> AccountLook {
        let look = AccountLook(at: now(), underWay: startsUnderWay, sent: startsSent, counted: unpriced.filter(\.isOver))
        look.asking = Task {
            do {
                look.account = try await provider.limits()
                look.isUnreadable = look.account == nil
                if look.isUnreadable { NSLog("Tako cloud: this boat key can't read the account's limits, so extra starts aren't counted") }
            } catch { NSLog("Tako cloud: boat's limits couldn't be read, so the next start's price isn't known: \(error)") }
            heard(look)
        }
        return look
    }

    /// boat has answered, or failed to. A price that comes after its start still counts towards today's limit.
    private func heard(_ look: AccountLook) {
        look.isAnswered = true
        guard !look.hasFailed else {
            look.late?.needsCounts = true
            return learn()
        }
        blindYes = nil
        if let account = look.account {
            if lastLook.map({ $0.at <= look.at }) ?? true { lastLook = look }
            for start in look.counted { price(start, account.price(later: max(0, look.sent - look.underWay - start.order)), account) }
            if let late = look.late { price(late, by: look, account) }
        } else {
            // This key never tells.
            unpriced = []
        }
        if let question, look.account != nil || question.gap == .noAnswer { settle(question, .known(look)) }
    }

    /// The price of a start that didn't wait for this answer, which was asked for before it.
    private func price(_ late: Start, by look: AccountLook, _ account: BoxAccountLimits) {
        let dollars = account.nextStartDollars ?? 0
        // Others of Tako's went first and may have taken what was included.
        let before = look.underWay + late.order - 1 - look.sent
        if dollars <= 0, before > 0, !account.hasClearRoom(taken: before) {
            late.needsCounts = true
            learn()
        } else {
            price(late, dollars, account)
        }
    }

    private func price(_ start: Start, _ dollars: Double, _ account: BoxAccountLimits) {
        guard unpriced.contains(where: { $0 === start }) else { return }
        unpriced.removeAll { $0 === start }
        guard dollars > 0 else { return }
        let extra = ExtraStart(key: start.key, at: start.at, dollars: dollars)
        start.extra = extra
        ledger.extraStarts = (ledger.extraStarts ?? []) + [extra]
        saveLedger()
        tell(start.key, .note("boat takes \(CloudSettings.dollars(dollars)) extra for this start, because \(account.usedUp). "
            + (start.agreed == nil ? "Its answer came too late to ask you first." : "You agreed to that before boat had said the price.")
            + " It counts towards today's cloud limit."))
    }

    // MARK: - A price nobody knows

    /// The reply to the question on screen, or to a new one: agents that start together share it.
    /// `isOwn`: it was asked for this project.
    private func ask(_ project: CloudProject, _ offer: ExtraStartOffer) async -> (PriceQuestion.Reply, isOwn: Bool) {
        let open = question ?? newQuestion(project, offer)
        let reply = await withCheckedContinuation { waiting in
            if let reply = open.reply { waiting.resume(returning: reply) } else { open.waiting.append(waiting) }
        }
        // One that was taken down has left the screen before anything else is asked.
        await open.asking?.value
        return (reply, open.key == project.key)
    }

    private func newQuestion(_ project: CloudProject, _ offer: ExtraStartOffer) -> PriceQuestion {
        let new = PriceQuestion(gap: offer.gap ?? .noAnswer, key: project.key)
        question = new
        new.asking = Task {
            let answer = await mayPay(project, offer)
            settle(new, answer == true ? .yes : .refused(answer == nil ? .nobody : .declined))
        }
        new.limit = Task {
            await questionPause(Self.questionLasts)
            settle(new, .refused(.unanswered))
        }
        learn()
        return new
    }

    /// The first reply counts. A question that still is on screen is taken down.
    private func settle(_ settled: PriceQuestion, _ reply: PriceQuestion.Reply) {
        guard settled.reply == nil else { return }
        settled.reply = reply
        if question === settled { question = nil }
        settled.asking?.cancel()
        settled.limit?.cancel()
        if case .yes = reply {
            if settled.gap == .noAnswer { blindYes = now() } else {
                ledger.unpricedYes = now()
                saveLedger()
            }
        }
        let waiting = settled.waiting
        settled.waiting = []
        waiting.forEach { $0.resume(returning: reply) }
    }

    /// Asks boat again every few seconds while a question is open or a price is owed that no look
    /// under way will bring.
    private func learn() {
        guard learning == nil, isPriceOwed else { return }
        learning = Task { [weak self, questionPause] in
            repeat { await questionPause(Self.priceStep) } while await self?.lookForPrice() == true
        }
    }

    /// Whether to go on.
    private func lookForPrice() async -> Bool {
        for start in unpriced where start.needsCounts && now().timeIntervalSince(start.at) > Self.priceLasts {
            unpriced.removeAll { $0 === start }
            tell(start.key, .note("boat hasn't said whether this start cost extra, so today's cloud limit doesn't count it. Your boat wallet shows it."))
        }
        if isPriceOwed { await look().asking?.value }
        if !isPriceOwed { learning = nil }
        return learning != nil
    }

    /// A question about a key that can't read prices has no answer to wait for.
    private var isPriceOwed: Bool { question?.gap == .noAnswer || unpriced.contains(where: \.needsCounts) }

    /// A create that is repeated because its answer was lost was agreed to and written down then.
    private func isPaid(_ key: String) -> Bool {
        guard let pending = openRequest(key) else { return false }
        func isIt(_ other: String, _ at: Date) -> Bool { other == key && abs(at.timeIntervalSince(pending.at)) < 60 }
        return (ledger.extraStarts ?? []).contains { isIt($0.key, $0.at) } || unpriced.contains { isIt($0.key, $0.at) }
    }

    private func wait(_ seconds: Int, _ project: CloudProject, _ pace: inout Pace, for error: Error, isQuiet: Bool = false) async throws {
        let seconds = max(1, seconds)
        guard let rule = (error as? BoxError)?.startRule, isQuiet || project.key != GoldenBox.project.key, pace.waited + seconds <= Self.longestPace else { throw error }
        if !isQuiet { tell(project.key, .step("\(rule); next try in \(seconds) s")) }
        await pause(Double(seconds))
        pace.waited += seconds
        try await checkWanted(project.key)
        if !isQuiet { tell(project.key, .step("Starting the box")) }
    }

    // MARK: - Agents whose panes were closed

    /// Ends an agent on its box. Written down first: a box that is stopped or out of reach ends it
    /// with its next setup. `mayStillStart`: a setup that could make its session isn't known to be
    /// over, so the note stays.
    func end(_ session: String, id: String? = nil, project: CloudProject, mayStillStart: Bool) async {
        guard let box = records[project.key]?.boxID else { return }
        endLater(session, project: project)
        guard running.contains(project.key), CloudTransport.isSafePathPart(session) else { return }
        let hooks = id.flatMap { CloudTransport.isSafePathPart($0) ? " \"/dev/shm/tako-hooks/\($0)\"" : nil } ?? ""
        let command = "tmux kill-session -t =\(session) 2>/dev/null; rm -rf \"$HOME/.tako/sessions/\(session).sh\" \"/dev/shm/tako-carry/\(session)\"\(hooks)\n" + BoxSignIn.release(session)
        let ran = try? await provider.run(box, command: command, env: [:], stdin: nil, timeoutSeconds: 20)
        if ran?.succeeded == true, !mayStillStart { ended([session], project: project) }
    }

    /// Ends those that a setup made after their panes were closed: noted as ended, and `alive`.
    func endStragglers(alive: Set<String>, open: Set<String>, project: CloudProject) async {
        for session in records[project.key]?.ended ?? [] where alive.contains(session) && !open.contains(session) {
            await end(session, project: project, mayStillStart: false)
        }
    }

    // MARK: - Today's limit

    /// How long `box` may be told to run: `wanted`, or what today's limit has left if that is less.
    private func allowance(_ key: String, box: String?, multiplier: Double?, wanted: Int, least: Int = BoxManager.minTTL) throws -> Int {
        let limit = limits().dailyDollars
        let left = Int(ledger.secondsLeft(for: box, multiplier: multiplier, limit: limit, now: now()) + 0.001)
        if left < wanted { cut.insert(key) } else { cut.remove(key) }
        guard left >= least else { throw BoxError.dailyLimit(spent: ledger.spentToday(now: now()), limit: limit) }
        guard let cap = limits().caps[CloudProject.projectKey(of: key)] else { return min(wanted, left) }
        let capLeft = Int(ledger.secondsLeft(for: box, under: cap, project: CloudProject.projectKey(of: key), multiplier: multiplier, now: now()) + 0.001)
        guard capLeft >= least else { throw BoxError.command(cap.usedUp) }
        return min(wanted, left, capLeft)
    }

    /// Writes the time down before boat is asked for it. Throws when it can't be saved: a box
    /// whose cost can't be counted isn't started.
    private func openRun(_ box: String, project: String, ttl: Int, multiplier: Double?) throws {
        ledger.open(box: box, project: project, until: now().addingTimeInterval(TimeInterval(ttl)), multiplier: multiplier, now: now())
        try persistLedger()
    }

    private func close(_ box: String) {
        ledger.close(box: box, now: now())
        saveLedger()
    }

    // MARK: - Reaching it

    private func endpoint(box: BoxInfo, access: BoxAccess) throws -> BoxEndpoint {
        let alias = "tako-\(box.id)"
        guard let offered = access.hostKey, !offered.isEmpty else {
            throw BoxError.badResponse("boat gave no host key for \(box.id); refusing to connect unpinned")
        }
        guard let hostKey = BoxText.hostKey(offered) else {
            throw BoxError.badResponse("boat gave a host key Tako can't read for \(box.id); refusing to connect unpinned")
        }
        let ip = access.ip ?? box.ip
        let nat = (access.sshEndpoint ?? box.sshEndpoint).flatMap(Self.splitHostPort)
        // These become lines of an ssh config on this Mac, where one more line can run a program.
        guard BoxText.isUser(access.user) else { throw BoxError.badResponse("boat gave a user name Tako won't use for \(box.id)") }
        guard ip.map(BoxText.isHost) ?? true, nat.map({ BoxText.isHost($0.host) && (1...65_535).contains($0.port) }) ?? true else {
            throw BoxError.badResponse("boat gave an address Tako won't use for \(box.id)")
        }
        try pinHostKey(alias: alias, key: hostKey)
        return BoxEndpoint(boxID: box.id, user: access.user,
                           ipv6: ip.flatMap { $0.contains(":") ? $0 : nil },
                           host4: nat?.host ?? ip.flatMap { $0.contains(":") ? nil : $0 },
                           port4: nat?.port ?? (ip.map { $0.contains(":") ? nil : 22 } ?? nil),
                           hostKeyAlias: alias, knownHostsPath: knownHostsURL.path)
    }

    /// One line per box alias; the key changes on every resume, so the line is replaced.
    private func pinHostKey(alias: String, key: String) throws {
        do {
            try FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existing: String
            do { existing = try String(contentsOf: knownHostsURL, encoding: .utf8) }
            catch CocoaError.fileReadNoSuchFile { existing = "" }
            var lines = existing.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(alias + " ") }
            lines.append("\(alias) \(key)")
            try (lines.joined(separator: "\n") + "\n").write(to: knownHostsURL, atomically: true, encoding: .utf8)
        } catch {
            throw BoxError.command("Tako couldn’t update the SSH host key for \(alias). Check access to ~/.tako/cloud/known_hosts and retry.")
        }
    }

    static func splitHostPort(_ value: String) -> (host: String, port: Int)? {
        guard let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]) else { return nil }
        return (String(value[..<colon]), port)
    }

    /// Whether the box runs, from the provider; nil when it can't say.
    func isUp(_ project: CloudProject) async -> Bool? {
        guard let id = records[project.key]?.boxID else { return false }
        do {
            let state = try await provider.info(id).state
            return state == .unknown ? nil : state.isUp
        } catch {
            return (error as? BoxError)?.isNotFound == true ? false : nil
        }
    }

    // MARK: - Keeping up and stopping

    /// Called about once a minute with what each project's agents are doing. Extends boxes in use,
    /// stops the others, and says what it stopped and what it is about to stop.
    ///
    /// Not `settled`: Tako is still bringing back the last run's sessions, so a box without panes
    /// may have agents at work. Only today's limit counts then; the rest starts from the first
    /// settled call.
    func heartbeat(_ activity: [String: BoxActivity], settled: Bool = true) async -> BoxReport {
        guard settled else { return await holdDailyLimit() }
        var report = BoxReport()
        await sweep(panes: !activity.isEmpty)
        for key in running.sorted() where !isStarting(key) && stopping[key] == nil {
            guard let id = records[key]?.boxID else { running.remove(key); continue }
            let state = activity[key] ?? BoxActivity(hasPanes: false)
            note(state, key: key)
            // Decided before boat is asked anything, so it holds while boat doesn't answer.
            let (reason, left) = verdict(key, box: id, state)
            if left <= 0 {
                if await stop(key, box: id) { report.stopped[key] = reason }
                continue
            }
            if await foundStopped(key, box: id) {
                // boat's own auto-stop is set to the same limits, and may be a minute ahead.
                report.stopped[key] = left <= 120 ? reason : cut.contains(key) ? .dailyLimit(dollars: limits().dailyDollars) : .itself
                continue
            }
            if let warning = warning(key, reason: reason, left: left) { report.warnings[key] = warning }
            if state.hasPanes, state.working, !isStarting(key) { await keepUp(key, box: id) }
        }
        report.limit = limitAhead()
        return report
    }

    /// Of the boxes a heartbeat found stopped, those that still are. With several to stop, the first
    /// may be started again before the last is done, and must not lose its link and agents then.
    func stillStopped(_ stopped: [String: BoxStop]) -> [String: BoxStop] {
        stopped.filter { !running.contains($0.key) && !isStarting($0.key) }
    }

    /// Today's limit, an hour and again ten minutes before it is reached; each once, and anew when
    /// the limit was changed.
    private func limitAhead() -> LimitAhead? {
        let limit = limits().dailyDollars
        let left = secondsUntilLimit(limit) - Self.limitMargin
        let stage = LimitAhead.stages.filter { left <= $0 }.count
        let said = limitSaid.limit == limit ? limitSaid.stage : 0
        limitSaid = (stage, limit)
        guard stage > said, left > 0 else { return nil }
        return LimitAhead(minutesLeft: Int((left / 60).rounded(.up)), spent: ledger.spentToday(now: now()), limit: limit,
                          boxes: ledger.runs.filter { $0.isOpen(at: now()) }.count)
    }

    private func holdDailyLimit() async -> BoxReport {
        var report = BoxReport()
        let limit = limits().dailyDollars
        for key in running.sorted() where !isStarting(key) && stopping[key] == nil {
            guard let id = records[key]?.boxID else { continue }
            if secondsUntilLimit(limit) <= Self.limitMargin {
                if await stop(key, box: id) { report.stopped[key] = .dailyLimit(dollars: limit) }
            } else if let cap = limits().caps[CloudProject.projectKey(of: key)], ledger.secondsUntil(cap, project: CloudProject.projectKey(of: key), now: now()) <= Self.limitMargin {
                if await stop(key, box: id) { report.stopped[key] = .swarmLimit(dollars: cap.dollars) }
            }
        }
        return report
    }

    private func note(_ state: BoxActivity, key: String) {
        if let sign = state.lastSign, sign > lastActive[key] ?? .distantPast { lastActive[key] = min(sign, now()) }
        if lastActive[key] == nil { lastActive[key] = now() }
        if state.hasPanes { paneless[key] = nil } else if paneless[key] == nil { paneless[key] = now() }
    }

    /// The first limit this box will reach, and the seconds until then (0 or less: now).
    private func verdict(_ key: String, box: String, _ state: BoxActivity) -> (BoxStop, TimeInterval) {
        let limits = limits()
        var candidates: [(BoxStop, TimeInterval)] = [
            (.dailyLimit(dollars: limits.dailyDollars), secondsUntilLimit(limits.dailyDollars) - Self.limitMargin),
        ]
        // A wake is not agent activity. Keep the old quiet clock and resume using
        // it after the grace period, even when the link never comes back.
        let date = now()
        let sinceWake = date.timeIntervalSince(lastWake.withLock { $0 })
        if !state.hasPanes || !(0..<Self.wakeGrace).contains(sinceWake) {
            let quiet = date.timeIntervalSince(lastActive[key] ?? date)
            candidates.append(state.working
                ? (.silent(minutes: limits.silentMinutes), Double(limits.silentMinutes) * 60 - quiet)
                : (.idle(minutes: limits.idleMinutes), Double(limits.idleMinutes) * 60 - quiet))
        }
        if let cap = limits.caps[CloudProject.projectKey(of: key)] {
            candidates.append((.swarmLimit(dollars: cap.dollars), ledger.secondsUntil(cap, project: CloudProject.projectKey(of: key), now: now()) - Self.limitMargin))
        }
        if let since = paneless[key] { candidates.append((.noPanes, Self.noPaneGrace - now().timeIntervalSince(since))) }
        return candidates.min { $0.1 < $1.1 }!
    }

    /// When today's limit is reached if every box that runs now keeps running.
    private func secondsUntilLimit(_ limit: Double) -> TimeInterval {
        let rate = ledger.runs.filter { $0.isOpen(at: now()) }.reduce(0) { $0 + $1.dollarsPerSecond }
        guard rate > 0 else { return .infinity }
        return (limit - ledger.spentToday(now: now())) / rate
    }

    private func warning(_ key: String, reason: BoxStop, left: TimeInterval) -> BoxWarning? {
        let ahead: TimeInterval
        switch reason {
        case .idle: ahead = 300
        case .silent, .dailyLimit, .swarmLimit: ahead = 600
        case .noPanes, .byUser, .itself: return nil
        }
        guard left <= ahead else { warned[key] = nil; return nil }
        guard warned[key] != reason else { return nil }
        warned[key] = reason
        return BoxWarning(reason: reason, minutesLeft: Int((left / 60).rounded(.up)))
    }

    /// Whether boat says the box is stopped. No answer is not a stop, and neither is a state that
    /// isn't documented as one: the box may still cost money, so it stays watched and counted.
    private func foundStopped(_ key: String, box: String) async -> Bool {
        var providerStop: Date?
        do {
            let info = try await provider.info(box)
            providerStop = info.stoppedAt
            if !info.hasStopped {
                if !info.state.isUp, !info.state.isStarting {
                    NSLog("Tako cloud: box \(box) is in state \(info.state.rawValue), which isn't a stop; still watching it")
                }
                // boat doesn't bill a box it is archiving.
                if info.state != .archiving { try? watch(info, project: key) }
                return false
            }
        } catch {
            guard (error as? BoxError)?.isNotFound == true else { return false }
        }
        guard !isStarting(key) else { return false }
        ended(key, box: box, stoppedAt: providerStop)
        return true
    }

    private func keepUp(_ key: String, box: String) async {
        guard now().timeIntervalSince(lastExtended[key] ?? .distantPast) >= 60 else { return }
        _ = await extend(key, box: box, ttl: ttlSeconds)
    }

    /// Gives a box more time, as far as today's limit goes. boat only ever lengthens it
    /// (`extendOnly`), so a longer one already set stays.
    private func extend(_ key: String, box: String, ttl: Int) async -> Bool {
        do {
            let allowed = try allowance(key, box: box, multiplier: nil, wanted: ttl, least: 60)
            try openRun(box, project: key, ttl: allowed, multiplier: nil)
            try await provider.extend(box, ttlSeconds: allowed)
            lastExtended[key] = now()
            return true
        } catch {
            NSLog("Tako cloud: extending box \(box) failed: \(error)")
            return false
        }
    }

    /// Extends the running boxes of these projects: to `ttlSeconds`, or the idle minutes when nil.
    @discardableResult
    func extend(_ keys: Set<String>, ttlSeconds: Int?) async -> [String] {
        var extended: [String] = []
        for key in keys.sorted() where running.contains(key) && stopping[key] == nil {
            guard let id = records[key]?.boxID else { continue }
            if await extend(key, box: id, ttl: ttlSeconds ?? self.ttlSeconds) { extended.append(id) }
        }
        return extended
    }

    /// Stops a project's box now (the user asked, or Tako is cleaning up).
    func stop(_ project: CloudProject) async throws { try await stop(key: project.key) }

    func stop(key: String) async throws {
        guard let id = records[key]?.boxID else { return }
        guard !isStarting(key) else { throw BoxError.command("Box \(id) is starting. Stop it once it is up") }
        guard await stop(key, box: id) else { throw BoxError.command("Box \(id) couldn't be stopped. Tako keeps trying") }
    }

    /// Deletes a stopped box and its disk, for good. `accepting`: what the user was told would be
    /// lost; when that is no longer what Tako knows, nothing is deleted.
    func delete(key: String, accepting: BoxLoss) async throws {
        guard let record = records[key] else { return }
        guard !running.contains(key), !isStarting(key), stopping[key] == nil else { throw BoxError.command("Box \(record.boxID) runs. Stop it first") }
        guard BoxLoss(record) == accepting else { throw BoxError.command("What is on box \(record.boxID) has changed since you were asked. Look again") }
        // A start meanwhile waits for this and then finds no box, rather than one being deleted.
        let task = Task { () -> Error? in
            defer { self.stopping[key] = nil }
            do { try await self.deleteStopped(record.boxID) } catch { return error }
            if self.records[key]?.boxID == record.boxID {
                self.records[key] = nil
                self.saveRecords()
            }
            return nil
        }
        stopping[key] = Task { await task.value == nil }
        if let failure = await task.value { throw failure }
    }

    /// boat is asked first: a box that runs after all, or another Mac's, is left alone.
    private func deleteStopped(_ id: String) async throws {
        guard let info = try await lookUp(id) else { return }
        if let mac = info.labels[Self.macKey], mac != macID { throw BoxError.command("Box \(id) belongs to another Mac") }
        guard info.hasStopped || info.state.isStopped else { throw BoxError.command("boat says box \(id) is \(info.state.rawValue), not stopped. Nothing was deleted") }
        try await retry { [provider] in try await provider.delete(id) }
    }

    /// Whether boat took the stop. Until it does, the box stays watched and is tried again.
    private func stop(_ key: String, box: String) async -> Bool {
        if let task = stopping[key] { return await task.value }
        let task = Task { [provider, beforeStop, search, retry = BoxRetry(limit: 20, pause: pause)] in
            async let cleared = beforeStop(box)
            // The last chance to look. Nobody ever works on the base box.
            if key != GoldenBox.project.key, let found = await search(box), self.records[key]?.boxID == box { self.note(found, project: key) }
            let verified = await cleared
            // A failed cleanup must not keep a billable machine running.
            if !verified { NSLog("Tako cloud: credential cleanup unverified for \(box)") }
            var done = true
            do {
                try await retry { try await provider.stop(box) }
            } catch {
                done = (error as? BoxError)?.isNotFound == true
                if !done { NSLog("Tako cloud: stopping box \(box) failed: \(error)") }
            }
            // Before anyone waiting for this goes on: a launch then finds the box stopped.
            if done { self.ended(key, box: box, credentialsCleared: verified) }
            self.stopping[key] = nil
            return done
        }
        stopping[key] = task
        return await task.value
    }

    private func ended(_ key: String, box: String, stoppedAt: Date? = nil, credentialsCleared: Bool? = nil) {
        running.remove(key)
        lastUp[key] = nil
        forgetAddress(box)
        (lastActive[key], lastExtended[key], paneless[key], warned[key]) = (nil, nil, nil, nil)
        if records[key]?.boxID == box {
            let detected = now()
            records[key]?.credentialsCleared = credentialsCleared
            records[key]?.stoppedAt = min(stoppedAt ?? detected, detected)
            saveRecords()
        }
        close(box)
    }

    // MARK: - Strays

    /// Finds this Mac's boxes that run without Tako watching them, at launch and every ten
    /// minutes while cloud is in use: one it knows is watched again, one it doesn't (a lost
    /// answer, a moved project, a duplicate) is stopped. Its disk stays.
    private func sweep(panes: Bool) async {
        guard panes || !running.isEmpty || ledger.hasOpenRun(at: now()), unreadable == nil,
              now().timeIntervalSince(lastSweep) >= Self.sweepEvery, inFlight.isEmpty, !isPreparing else { return }
        guard let boxes = try? await provider.list(label: Self.macKey, value: macID) else { return }
        lastSweep = now()
        // A box being created meanwhile is not a stray.
        guard inFlight.isEmpty, !isPreparing else { return }
        let known = Dictionary(records.map { ($0.value.boxID, $0.key) }, uniquingKeysWith: { first, _ in first })
        for box in boxes where box.labels[Self.macKey] == macID && !box.hasStopped && box.state != .archiving {
            if let key = known[box.id] {
                if !running.contains(key) { try? watch(box, project: key) }
            } else {
                await stopStray(box)
            }
        }
    }

    private func stopStray(_ box: BoxInfo) async {
        if !(await beforeStop(box.id)) { NSLog("Tako cloud: stray box credential cleanup unverified for \(box.id)") }
        do {
            try await provider.stop(box.id)
            NSLog("Tako cloud: stopped box \(box.id), which no project uses")
            close(box.id)
        } catch {
            NSLog("Tako cloud: box \(box.id), which no project uses, couldn't be stopped: \(error)")
        }
    }

    // MARK: - Files

    /// Nothing is written over a file that couldn't be read: its contents may still be right.
    private func saveRecords() {
        guard unreadable == nil else { return }
        do { try write(records, to: storeURL) } catch { NSLog("Tako cloud: couldn't save \(storeURL.path): \(error)") }
    }

    private func saveLedger() {
        do { try persistLedger() } catch { NSLog("Tako cloud: \(error)") }
    }

    private func persistLedger() throws {
        if let unreadable { throw BoxError.command("Tako can't read \(unreadable), so it writes nothing there") }
        ledger.prune(now: now())
        do { try write(ledger, to: ledgerURL) } catch {
            throw BoxError.command("Tako couldn't write down what the box costs (\(error.localizedDescription)), so it won't keep one running")
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try CloudSettings.makePrivateFolder(url.deletingLastPathComponent())
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
