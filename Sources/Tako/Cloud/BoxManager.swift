import CryptoKit
import Foundation

/// A repository that runs on a box: its main checkout on the Mac, named for the box.
struct CloudProject: Hashable, Sendable {
    /// The main checkout's root on the Mac (a worktree's parent repository).
    var root: String
    /// The repository's folder name; the clone lives at ~/work/<name> on the box.
    var name: String

    /// Stable across renames of the label and safe in boat labels and file names.
    var key: String {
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

/// What Tako remembers per project in `cloud/boxes.json`.
struct BoxRecord: Codable, Equatable {
    var boxID: String
    /// The `BoxBootstrap.version` last run on this box; nil until it has run.
    var bootstrapVersion: Int?
}

/// One box per project: resumes or creates it on demand, keeps it alive while its agents work,
/// and stops it after the idle setting. Limit errors are thrown as they are, never retried
/// into, so the pane can say which limit it hit.
actor BoxManager {
    static let labelKey = "tako-project"
    /// boat's trial caps auto-stop at 2 h.
    static let maxTTL = 7200
    static let minTTL = 300

    private let provider: BoxProvider
    private let storeURL: URL
    private let knownHostsURL: URL
    private let now: @Sendable () -> Date
    private let pause: @Sendable (Double) async -> Void
    private let idleMinutes: @Sendable () -> Int
    private let publicKey: @Sendable () -> String?
    private let upTimeout: TimeInterval

    private var records: [String: BoxRecord]
    private var inFlight: [String: Task<BoxEndpoint, Error>] = [:]
    /// Boxes Tako brought up and has not seen stop, by project key.
    private(set) var running: Set<String> = []
    private var lastActive: [String: Date] = [:]
    private var lastExtended: [String: Date] = [:]

    init(provider: BoxProvider, directory: URL,
         now: @escaping @Sendable () -> Date = { Date() },
         pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         idleMinutes: @escaping @Sendable () -> Int = { CloudSettings.idleMinutes },
         publicKey: @escaping @Sendable () -> String? = { CloudTransport.publicKey() },
         upTimeout: TimeInterval = 300) {
        self.provider = provider
        self.storeURL = directory.appendingPathComponent("boxes.json")
        self.knownHostsURL = directory.appendingPathComponent("known_hosts")
        self.now = now
        self.pause = pause
        self.idleMinutes = idleMinutes
        self.publicKey = publicKey
        self.upTimeout = upTimeout
        self.records = (try? JSONDecoder().decode([String: BoxRecord].self, from: Data(contentsOf: storeURL))) ?? [:]
    }

    var ttlSeconds: Int { max(Self.minTTL, min(Self.maxTTL, idleMinutes() * 60)) }

    func record(for project: CloudProject) -> BoxRecord? { records[project.key] }

    func markBootstrapped(_ project: CloudProject, version: Int) {
        guard var record = records[project.key] else { return }
        record.bootstrapVersion = version
        records[project.key] = record
        save()
    }

    /// Returns how to reach the project's box. With `mayStart` (the user asked for it) a stopped
    /// box is resumed and a missing one created; without, either throws `BoxError.stopped`, so
    /// nothing automatic ever starts a machine. Concurrent calls of one kind share an attempt.
    func ensureRunning(_ project: CloudProject, mayStart: Bool) async throws -> BoxEndpoint {
        let attempt = project.key + (mayStart ? "+start" : "")
        if let task = inFlight[attempt] { return try await task.value }
        let task = Task { try await self.bringUp(project, mayStart: mayStart) }
        inFlight[attempt] = task
        defer { inFlight[attempt] = nil }
        return try await task.value
    }

    private func bringUp(_ project: CloudProject, mayStart: Bool) async throws -> BoxEndpoint {
        // Before anything that could cost money: without the key the box would be unreachable.
        guard let key = publicKey() else {
            throw BoxError.command("No SSH key at \(CloudTransport.keyPath): Tako connects to boxes with it")
        }
        var info = try await existingBox(for: project)
        if info == nil {
            guard mayStart else { throw BoxError.stopped }
            info = try await provider.create(BoxCreateRequest(name: "tako-\(project.name)", ttlSeconds: ttlSeconds,
                                                              labels: [Self.labelKey: project.key, "tako": "1"]))
        }
        guard var box = info else { throw BoxError.badResponse("no box") }
        if records[project.key]?.boxID != box.id {
            records[project.key] = BoxRecord(boxID: box.id, bootstrapVersion: nil)
            save()
        }
        box = try await waitUntilUp(box, mayStart: mayStart)
        running.insert(project.key)
        lastActive[project.key] = now()
        lastExtended[project.key] = now()
        let access = try await provider.authorizeSSH(box.id, publicKey: key)
        return try endpoint(box: box, access: access)
    }

    /// The recorded box, or one carrying the project's label (Tako's record was lost), unless
    /// it is gone for good.
    private func existingBox(for project: CloudProject) async throws -> BoxInfo? {
        if let id = records[project.key]?.boxID {
            do {
                let info = try await provider.info(id)
                if info.state != .cancelled { return info }
            } catch let error as BoxError where error.isNotFound {
                records[project.key] = nil
                save()
            }
        }
        return try await provider.list(label: Self.labelKey, value: project.key)
            .first { $0.state != .cancelled }
    }

    /// Polls until the box accepts SSH, resuming it once if it is stopped and `mayStart`.
    private func waitUntilUp(_ start: BoxInfo, mayStart: Bool) async throws -> BoxInfo {
        var box = start
        var resumed = false
        let deadline = now().addingTimeInterval(upTimeout)
        while !box.state.isUp {
            if box.state == .cancelled { throw BoxError.command("boat cancelled box \(box.id): it could not get a machine") }
            if box.state.isStopped && !mayStart { throw BoxError.stopped }
            if box.state.isStopped && !resumed {
                do {
                    try await provider.resume(box.id, ttlSeconds: ttlSeconds)
                } catch BoxError.conflict(let code, _) where code == "sandbox_resuming" || code == "sandbox_stopping" {
                    // Already on its way; keep polling.
                }
                resumed = true
            }
            guard now() < deadline else { throw BoxError.timedOut("box \(box.id) to start (state \(box.state.rawValue))") }
            await pause(3)
            box = try await provider.info(box.id)
        }
        return box
    }

    private func endpoint(box: BoxInfo, access: BoxAccess) throws -> BoxEndpoint {
        let alias = "tako-\(box.id)"
        guard let hostKey = access.hostKey, !hostKey.isEmpty else {
            throw BoxError.badResponse("boat gave no host key for \(box.id); refusing to connect unpinned")
        }
        pinHostKey(alias: alias, key: hostKey)
        let ip = access.ip ?? box.ip
        let nat = (access.sshEndpoint ?? box.sshEndpoint).flatMap(Self.splitHostPort)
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
            return try await provider.info(id).state.isUp
        } catch {
            return (error as? BoxError)?.isNotFound == true ? false : nil
        }
    }

    // MARK: - Idle

    /// Called about once a minute with the projects whose agents are active. Extends active
    /// boxes, stops ones idle past the setting, and returns the projects whose box is now
    /// stopped (by Tako, or on its own when its auto-stop ran out), so their panes can say so.
    func heartbeat(active: Set<String>) async -> Set<String> {
        var stopped = Set<String>()
        let idleLimit = TimeInterval(idleMinutes() * 60)
        for key in running {
            guard let id = records[key]?.boxID else { running.remove(key); continue }
            let info: BoxInfo
            do {
                info = try await provider.info(id)
            } catch {
                if (error as? BoxError)?.isNotFound == true { running.remove(key); stopped.insert(key) }
                continue
            }
            if !info.state.isUp && !info.state.isStarting {
                running.remove(key)
                stopped.insert(key)
                continue
            }
            if active.contains(key) {
                lastActive[key] = now()
                if now().timeIntervalSince(lastExtended[key] ?? .distantPast) >= 60 {
                    if (try? await provider.extend(id, ttlSeconds: ttlSeconds)) != nil { lastExtended[key] = now() }
                }
            } else if now().timeIntervalSince(lastActive[key] ?? now()) >= idleLimit {
                do {
                    try await provider.stop(id)
                    running.remove(key)
                    stopped.insert(key)
                } catch {
                    NSLog("Tako cloud: stopping idle box \(id) failed: \(error)")
                }
            }
        }
        return stopped
    }

    /// Extends the TTL of these projects' running boxes: to `ttlSeconds`, or the idle minutes
    /// when nil. boat only ever lengthens it (`extendOnly`), so a longer one already set stays.
    @discardableResult
    func extend(_ keys: Set<String>, ttlSeconds: Int?) async -> [String] {
        var extended: [String] = []
        for key in keys.sorted() where running.contains(key) {
            guard let id = records[key]?.boxID else { continue }
            do {
                try await provider.extend(id, ttlSeconds: ttlSeconds ?? self.ttlSeconds)
                lastExtended[key] = now()
                extended.append(id)
            } catch {
                NSLog("Tako cloud: extending box \(id) failed: \(error)")
            }
        }
        return extended
    }

    /// Stops a project's box now (the user asked, or Tako is cleaning up).
    func stop(_ project: CloudProject) async throws {
        guard let id = records[project.key]?.boxID else { return }
        try await provider.stop(id)
        running.remove(project.key)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: .atomic)
    }
}
