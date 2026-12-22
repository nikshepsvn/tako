import CryptoKit
import Foundation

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
    /// When Tako saw it stop. boat keeps a stopped box's disk for `BoxManager.diskKeptDays`.
    var stoppedAt: Date?
    /// tmux sessions of panes closed while the box couldn't be told, to end on its next setup.
    var ended: [String]?
    /// boat refused to resume it because its disk is gone, which its state alone doesn't show.
    var expired: Bool?
}

/// Commits, files and stashes on a box that no remote has.
struct BoxWork: Codable, Equatable, Sendable {
    var unpushed: Int
    var changed: Int
    /// Nil in records from before Tako counted them.
    var stashes: Int?
    /// git couldn't read all of it, so there may be more than the numbers say.
    var isUnread: Bool?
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
    /// What the user allowed for cloud helpers, by project key, below today's limit.
    var caps: [String: SpendCap] = [:]

    static var current: BoxLimits {
        BoxLimits(idleMinutes: CloudSettings.idleMinutes, silentMinutes: CloudSettings.silentMinutes, dailyDollars: CloudSettings.dailyDollars,
                  caps: SwarmCaps.current)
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
    static let sweepEvery: TimeInterval = 600
    /// Today's limit stops boxes a minute early: the next heartbeat would be past it.
    static let limitMargin: TimeInterval = 60

    private let provider: BoxProvider
    private let storeURL: URL
    private let ledgerURL: URL
    private let knownHostsURL: URL
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Double) async -> Void
    private let limits: @Sendable () -> BoxLimits
    private let publicKey: @Sendable () -> String?
    private let upTimeout: TimeInterval
    let macID: String

    private var records: [String: BoxRecord]
    private(set) var ledger: BoxLedger
    /// Files Tako can't read. It starts nothing then: it could no longer say which boxes are its
    /// own, or what they have cost.
    private var unreadable: String?
    private var inFlight: [String: Task<BoxEndpoint, Error>] = [:]
    private var stopping: [String: Task<Bool, Never>] = [:]
    /// Takes the user's sign-ins off a box; answers within seconds, whatever the box does.
    private let beforeStop: @Sendable (String) async -> Void
    /// Boxes Tako brought up and has not seen stop, by project key.
    private(set) var running: Set<String> = []
    private var lastActive: [String: Date] = [:]
    private var lastExtended: [String: Date] = [:]
    private var paneless: [String: Date] = [:]
    /// The last thing each project was warned of, so it is said once.
    private var warned: [String: BoxStop] = [:]
    /// Projects whose box got less time than asked, because of today's limit.
    private var cut: Set<String> = []
    private var lastSweep = Date.distantPast

    init(provider: BoxProvider, directory: URL,
         now: @escaping @Sendable () -> Date = { Date() },
         pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         limits: @escaping @Sendable () -> BoxLimits = { .current },
         publicKey: @escaping @Sendable () -> String? = { BoxSSHKey().publicKey },
         upTimeout: TimeInterval = 300, macID: String = CloudSettings.macID,
         beforeStop: @escaping @Sendable (String) async -> Void = { _ in }) {
        self.beforeStop = beforeStop
        self.provider = provider
        self.storeURL = directory.appendingPathComponent(CloudFile.boxes)
        self.ledgerURL = directory.appendingPathComponent(CloudFile.usage)
        self.knownHostsURL = directory.appendingPathComponent("known_hosts")
        self.now = now
        self.pause = pause
        self.limits = limits
        self.publicKey = publicKey
        self.upTimeout = upTimeout
        self.macID = macID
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

    func record(for project: CloudProject) -> BoxRecord? { records[project.key] }
    var allRecords: [String: BoxRecord] { records }

    /// Every box Tako has or is starting, by key, for choosing where an agent goes.
    var machines: [String: BoxMachine] {
        let starting = inFlight.keys.filter { $0.hasSuffix("+start") }.map { String($0.dropLast("+start".count)) }
        let keys = Set(records.keys).union(running).union(starting)
        return Dictionary(uniqueKeysWithValues: keys.map { key in
            let record = records[key]
            return (key, BoxMachine(id: record?.boxID, runs: (running.contains(key) && stopping[key] == nil) || starting.contains(key),
                                    isGone: record?.expired == true,
                                    multiplier: ledger.runs.last { $0.box == record?.boxID }?.multiplier ?? 1))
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
        records[key]?.work = work
        saveRecords()
    }

    func endLater(_ session: String, project: CloudProject) {
        guard records[project.key] != nil else { return }
        records[project.key]?.ended = (records[project.key]?.ended ?? []).filter { $0 != session } + [session]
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

    /// Returns how to reach the project's box. Asked only to attach, a stopped or missing box
    /// throws `BoxError.stopped`. Concurrent calls of one kind share an attempt.
    func ensureRunning(_ project: CloudProject, _ ask: Ask) async throws -> BoxEndpoint {
        // Someone who may start it is doing so: joining that costs nothing more.
        if !ask.mayStart, let starting = inFlight[project.key + "+start"] { return try await starting.value }
        let attempt = project.key + (ask.mayStart ? "+start" : "")
        if let task = inFlight[attempt] { return try await task.value }
        let task = Task { try await self.bringUp(project, ask) }
        inFlight[attempt] = task
        defer { inFlight[attempt] = nil }
        return try await task.value
    }

    private func isStarting(_ key: String) -> Bool { inFlight[key] != nil || inFlight[key + "+start"] != nil }

    private func bringUp(_ project: CloudProject, _ ask: Ask) async throws -> BoxEndpoint {
        // Before anything that could cost money: without the key the box would be unreachable.
        guard let key = publicKey() else {
            throw BoxError.command("No SSH key pair at \(abbreviateHome(CloudTransport.keyPath)): Tako connects to boxes with it. " + CloudSettings.setupHint)
        }
        if let unreadable {
            throw BoxError.command("Tako can't read \(unreadable), so it can't tell its boxes or what they cost. Fix or delete the file and restart Tako")
        }
        // An idle stop already on its way must finish: a box told to stop is not one to attach to.
        _ = await stopping[project.key]?.value
        var info = try await existingBox(for: project, ask)
        if info == nil {
            guard ask.mayStart else { throw BoxError.stopped }
            info = try await create(for: project)
        }
        guard let found = info else { throw BoxError.badResponse("no box") }
        if records[project.key]?.boxID != found.id {
            records[project.key] = BoxRecord(boxID: found.id, bootstrapVersion: nil)
            saveRecords()
        }
        lastActive[project.key] = now()
        let box = try await waitUntilUp(found, project: project, ask)
        lastActive[project.key] = now()
        let access = try await retry { [provider] in try await provider.authorizeSSH(box.id, publicKey: key) }
        return try endpoint(box: box, access: access)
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
        let found = try await retry { [provider] in try await provider.list(label: Self.labelKey, value: project.key) }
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
        } else if record.work != nil {
            work = "When Tako last looked, everything on it was pushed."
        } else {
            work = "Anything on it that was not pushed is gone with it."
        }
        return "This project's cloud box \(record.boxID) can't be used again: \(reason). \(work)"
    }

    /// Creates the project's box. The request is written down first and repeated as it was until
    /// boat has given a clear answer, so a lost answer never leaves a second box running.
    private func create(for project: CloudProject) async throws -> BoxInfo {
        var pending = ledger.creating[project.key]
        // boat forgets a key after 24 hours.
        if let old = pending, now().timeIntervalSince(old.at) > 23 * 3600 { pending = nil }
        let ttl = try allowance(project.key, box: pending?.request.idempotencyKey, multiplier: nil, wanted: pending?.request.ttlSeconds ?? ttlSeconds)
        let request = pending?.request ?? BoxCreateRequest(
            name: project.boxName, ttlSeconds: ttl,
            labels: [Self.labelKey: project.key, Self.macKey: macID, "tako": "1"])
        // A repeated request asks for the same time as before; there must still be room for it.
        guard ttl >= request.ttlSeconds else { throw BoxError.dailyLimit(spent: ledger.spentToday(now: now()), limit: limits().dailyDollars) }
        if ledger.openRun(request.idempotencyKey, at: now()) == nil { ledger.close(box: request.idempotencyKey, now: now()) }
        ledger.creating[project.key] = BoxLedger.Pending(request: request, at: pending?.at ?? now())
        try openRun(request.idempotencyKey, project: project.key, ttl: request.ttlSeconds, multiplier: nil)
        let box: BoxInfo
        do {
            box = try await retry { [provider] in try await provider.create(request) }
        } catch {
            if (error as? BoxError)?.isUncertain != true {
                ledger.creating[project.key] = nil
                ledger.runs.removeAll { $0.box == request.idempotencyKey }
                saveLedger()
            }
            throw error
        }
        ledger.creating[project.key] = nil
        ledger.rename(request.idempotencyKey, to: box.id)
        saveLedger()
        return box
    }

    /// Polls until the box accepts SSH, resuming it once if it is stopped and the user asked.
    private func waitUntilUp(_ start: BoxInfo, project: CloudProject, _ ask: Ask) async throws -> BoxInfo {
        var box = start
        var resumedAfter: Double?
        var waited = 0.0
        let deadline = now().addingTimeInterval(upTimeout)
        while !box.state.isUp {
            if let reason = Self.lossReason(box, macID: macID) {
                throw BoxError.command("Box \(box.id) didn't start: \(reason)" + (box.failure.map { " (\($0))" } ?? ""))
            }
            if box.state.isStopped && !ask.mayStart { throw BoxError.stopped }
            if box.state.isStopped, resumedAfter == nil {
                try await resume(box, project: project)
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
            await pause(1)
            waited += 1
            box = try await retry { [provider, id = box.id] in try await provider.info(id) }
        }
        try watch(box, project: project.key)
        return box
    }

    private func resume(_ box: BoxInfo, project: CloudProject) async throws {
        ledger.close(box: box.id, now: now())
        let ttl = try allowance(project.key, box: box.id, multiplier: box.billingMultiplier, wanted: ttlSeconds)
        let opened = now()
        try openRun(box.id, project: project.key, ttl: ttl, multiplier: box.billingMultiplier)
        running.insert(project.key)
        records[project.key]?.stoppedAt = nil
        saveRecords()
        do {
            try await retry { [provider] in
                do {
                    try await provider.resume(box.id, ttlSeconds: ttl)
                } catch BoxError.conflict(let code, _) where code == "sandbox_resuming" {
                    // Already on its way; keep polling.
                }
            }
        } catch {
            if (error as? BoxError)?.isUncertain != true {
                ledger.cancel(box: box.id, openedAt: opened)
                running.remove(project.key)
                saveLedger()
            }
            if case BoxError.conflict("snapshot_data_expired", _) = error, let record = records[project.key] {
                records[project.key]?.expired = true
                saveRecords()
                throw BoxError.lost(Self.lossMessage(record, reason: Self.expired))
            }
            throw error
        }
    }

    /// Notes a box that runs, whoever started it, so it is stopped and paid for by the same rules.
    private func watch(_ box: BoxInfo, project key: String) throws {
        running.insert(key)
        if lastActive[key] == nil { lastActive[key] = now() }
        let known = ledger.openRun(box.id, at: now())
        let until = box.archiveAfter ?? known?.deadline ?? now().addingTimeInterval(TimeInterval(box.ttlSeconds ?? ttlSeconds))
        if known?.deadline == until, box.billingMultiplier == nil || known?.multiplier == box.billingMultiplier { return }
        ledger.open(box: box.id, project: key, until: until, multiplier: box.billingMultiplier, now: now())
        try persistLedger()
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
        pinHostKey(alias: alias, key: hostKey)
        let ip = access.ip ?? box.ip
        let nat = (access.sshEndpoint ?? box.sshEndpoint).flatMap(Self.splitHostPort)
        // These become lines of an ssh config on this Mac, where one more line can run a program.
        guard BoxText.isUser(access.user) else { throw BoxError.badResponse("boat gave a user name Tako won't use for \(box.id)") }
        guard ip.map(BoxText.isHost) ?? true, nat.map({ BoxText.isHost($0.host) && (1...65_535).contains($0.port) }) ?? true else {
            throw BoxError.badResponse("boat gave an address Tako won't use for \(box.id)")
        }
        return BoxEndpoint(boxID: box.id, user: access.user,
                           ipv6: ip.flatMap { $0.contains(":") ? $0 : nil },
                           host4: nat?.host ?? ip.flatMap { $0.contains(":") ? nil : $0 },
                           port4: nat?.port ?? (ip.map { $0.contains(":") ? nil : 22 } ?? nil),
                           hostKeyAlias: alias, knownHostsPath: knownHostsURL.path)
    }

    /// One line per box alias; the key changes on every resume, so the line is replaced.
    private func pinHostKey(alias: String, key: String) {
        try? FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existing = (try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? ""
        var lines = existing.split(separator: "\n").map(String.init).filter { !$0.hasPrefix(alias + " ") }
        lines.append("\(alias) \(key)")
        try? (lines.joined(separator: "\n") + "\n").write(to: knownHostsURL, atomically: true, encoding: .utf8)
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
        return report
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
        let quiet = now().timeIntervalSince(lastActive[key] ?? now())
        var candidates: [(BoxStop, TimeInterval)] = [
            state.working ? (.silent(minutes: limits.silentMinutes), Double(limits.silentMinutes) * 60 - quiet)
                : (.idle(minutes: limits.idleMinutes), Double(limits.idleMinutes) * 60 - quiet),
            (.dailyLimit(dollars: limits.dailyDollars), secondsUntilLimit(limits.dailyDollars) - Self.limitMargin),
        ]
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
        do {
            let info = try await provider.info(box)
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
        ended(key, box: box)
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
        let task = Task { [provider, beforeStop, retry = BoxRetry(limit: 20, pause: pause)] in
            await beforeStop(box)
            var done = true
            do {
                try await retry { try await provider.stop(box) }
            } catch {
                done = (error as? BoxError)?.isNotFound == true
                if !done { NSLog("Tako cloud: stopping box \(box) failed: \(error)") }
            }
            // Before anyone waiting for this goes on: a launch then finds the box stopped.
            if done { self.ended(key, box: box) }
            self.stopping[key] = nil
            return done
        }
        stopping[key] = task
        return await task.value
    }

    private func ended(_ key: String, box: String) {
        running.remove(key)
        (lastActive[key], lastExtended[key], paneless[key], warned[key]) = (nil, nil, nil, nil)
        if records[key]?.boxID == box {
            records[key]?.stoppedAt = now()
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
              now().timeIntervalSince(lastSweep) >= Self.sweepEvery, inFlight.isEmpty else { return }
        guard let boxes = try? await provider.list(label: Self.macKey, value: macID) else { return }
        lastSweep = now()
        // A box being created meanwhile is not a stray.
        guard inFlight.isEmpty else { return }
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
        await beforeStop(box.id)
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
