import Foundation

/// One move of an agent between this Mac and its project's box, as written to
/// `cloud/moves/<session>.json` before each step is taken. There is one moment that decides where
/// the agent lives: the write of `.switched`. Before it the agent is where it was, whatever has
/// been copied or started elsewhere; from it on, it is where it was going. A Tako that crashed in
/// between reads this at the next launch and ends up with the same one agent.
struct MoveRecord: Codable, Equatable {
    enum Direction: String, Codable { case toBox, toMac }

    enum Step: Int, Codable, CaseIterable, Comparable {
        /// For the turn to end. Nothing has been copied.
        case waiting
        case packing
        case sending
        /// The copy where it is going may run from here on. It has been given nothing to do.
        case starting
        /// It is up: the other one ends.
        case switched

        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    var session: UUID
    var direction: Direction
    var step: Step
    /// The session as it was, and as it is after the move (known once the copy has its folder).
    var old: LaunchSpec
    var new: LaunchSpec?
    var projectRoot: String
    var projectName: String
    /// Which of the project's boxes it goes to or comes from; nil is the first.
    var box: Int?
    /// What the agent is told once it is at its new place.
    var notice: String?
    /// Written before any of it is there, so nothing a crash leaves is without a name.
    var copied: Copied?

    /// What a move puts at the new place, and what it was when it was packed.
    struct Copied: Codable, Equatable {
        /// The agent's folder; on a box as seen from the project's clone.
        var path: String
        var branch: String
        var commit: String
        var tree: String
        /// The transcript's hash.
        var talk: String
        /// The account's folder on a box (`BoxSignIn.claudeHome`).
        var claudeHome: String?
        /// Codex's exact rollout basename. Older records lack proof of which file to undo.
        var rollout: String?
        /// Its other branches, and the commit of each.
        var others: [String: String] = [:]
    }

    var project: CloudProject { CloudProject(root: projectRoot, name: projectName, box: box ?? 1) }
    var hasSwitched: Bool { step == .switched && new != nil }
    /// Where the agent lives by this record.
    var home: LaunchSpec { hasSwitched ? new ?? old : old }
    /// The box may still have a copy that isn't the agent, running or on its way.
    var leavesCopyOnBox: Bool { direction == .toBox ? !hasSwitched && step >= .sending : hasSwitched }
    /// The agent goes on there, and beside it may lie what the move had packed.
    var leavesParcelOnBox: Bool { direction == .toMac && !hasSwitched && step >= .packing }

    /// What a move that was cut off had put on this Mac and is still here, by name. It is only named,
    /// never deleted: the box may be gone by now, and then this is all there is. Blocking: asks git.
    func leftHere() -> String? {
        guard direction == .toMac, !hasSwitched, let new else { return nil }
        func has(_ arguments: [String]) -> Bool { Git.run(["for-each-ref", "--count=1"] + arguments, at: projectRoot)?.isEmpty == false }
        var names = [new.workPath, MoveLanding.aside(new.workPath, root: projectRoot)].filter(FileManager.default.fileExists).map { "the folder \(abbreviateHome($0))" }
        if let copied {
            let branches = [(copied.branch, copied.commit)] + copied.others.sorted { $0.key < $1.key }
            names += branches.filter { has(["--contains", $0.1, "refs/heads/" + $0.0]) }.map { "branch \($0.0)" }
        }
        let refs = MoveLanding.refs(new.workPath)
        if has([refs]) { names.append("commits under \(refs)") }
        guard !names.isEmpty else { return nil }
        return BoxText.printable(names.prefix(20).joined(separator: ", ")) + (names.count > 20 ? " and \(names.count - 20) more" : "")
    }

    /// What the move put on the box, or packed there, and couldn't take away; for the agent's card.
    var stillOnBox: String {
        (direction == .toMac ? "What it had packed is still on the box" : "A copy of its work is still on the box" + (copied.map { ", in \(place($0))" } ?? ""))
            + ". Tako takes it away once it reaches that box again"
    }
    func words(for left: MoveBoxes.Left) -> String? {
        switch left {
        case .nothing: return nil
        case .work: return changedOnBox
        case .unknown: return stillOnBox
        }
    }
    var changedOnBox: String {
        "The copy that a move had left on the box has changes of its own, so it stays" + (copied.map { ", in " + place($0) } ?? "")
    }
    func place(_ copied: Copied) -> String { "~/work/\(project.name)/\(copied.path) on branch \(copied.branch)" }

    /// What the agent's card says of a move that Tako didn't live to finish. `left`: what is still
    /// at the place it didn't get to.
    func afterCrash(left: String?) -> String {
        let place = home.isCloud ? "in the cloud" : "on this Mac"
        if hasSwitched { return "Tako stopped during its move, which was done: it goes on \(place)" }
        return "Tako stopped during its move, so it goes on \(place), where it was"
            + (left.map { ". What had arrived \(direction == .toBox ? "on the box" : "here") is a copy: \($0)" } ?? "")
    }
}

extension LaunchSpec {
    /// This session where `place` is. Everything else about it, such as a new name, stays its own.
    func living(at place: LaunchSpec) -> LaunchSpec {
        var spec = self
        spec.sessionEnv = place.sessionEnv
        spec.returnedConversation = place.returnedConversation
        (spec.cloud, spec.cloudBox, spec.cwd, spec.forkOf) = (place.cloud, place.cloudBox, place.cwd, place.forkOf)
        (spec.worktreeName, spec.worktreeBranch, spec.baseBranch) = (place.worktreeName, place.worktreeBranch, place.baseBranch)
        (spec.port, spec.portSlot, spec.options, spec.agentSessionId) = (place.port, place.portSlot, place.options, place.agentSessionId)
        return spec
    }
}

/// The folder of those records. Small files, written whole or not at all.
struct MoveJournal: Sendable {
    var folder: URL

    init(directory: URL = CloudSessions.directory) { folder = directory.appendingPathComponent("moves") }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    /// Throws when it can't be written: a step that can't be written down isn't taken.
    func write(_ record: MoveRecord) throws {
        try CloudSettings.makePrivateFolder(folder)
        try JSONEncoder().encode(record).write(to: file(record.session), options: .atomic)
    }

    private func leftFile(_ id: UUID) -> URL { folder.appendingPathComponent("left/\(id.uuidString).json") }

    /// Kept for as long as the agent is on its box.
    func remember(_ left: MoveLeft, of id: UUID) throws {
        do {
            try CloudSettings.makePrivateFolder(folder.appendingPathComponent("left"))
            try JSONEncoder().encode(left).write(to: leftFile(id), options: .atomic)
        } catch { throw MoveFailure("Tako couldn't write down the move: \(error.localizedDescription)") }
    }

    func left(of id: UUID) -> MoveLeft? { (try? Data(contentsOf: leftFile(id))).flatMap { try? JSONDecoder().decode(MoveLeft.self, from: $0) } }
    func forgetLeft(_ id: UUID) { try? FileManager.default.removeItem(at: leftFile(id)) }

    /// What a failed move couldn't take off a box again, for when that is next reached.
    private var behind: URL { folder.appendingPathComponent("behind") }
    private func behindFile(_ record: MoveRecord) -> URL {
        behind.appendingPathComponent("\(record.session.uuidString)-\(record.direction.rawValue)\(record.new?.worktreeName.map { "-" + $0 } ?? "").json")
    }

    func leave(_ record: MoveRecord) throws {
        try CloudSettings.makePrivateFolder(behind)
        try JSONEncoder().encode(record).write(to: behindFile(record), options: .atomic)
    }

    func leftBehind() -> [MoveRecord] {
        ((try? FileManager.default.contentsOfDirectory(atPath: behind.path)) ?? []).sorted().compactMap { name in
            do { return try JSONDecoder().decode(MoveRecord.self, from: Data(contentsOf: behind.appendingPathComponent(name))) } catch {
                EventLog.record("error", "couldn't read what a move left on a box, \(name): \(error)")
                return nil
            }
        }
    }

    func forget(_ record: MoveRecord) { try? FileManager.default.removeItem(at: behindFile(record)) }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    /// The moves the last run of Tako didn't finish, and the files that can't be read. Those say
    /// nothing, so their agents stay where sessions.json has them.
    func unfinished() -> (records: [MoveRecord], unreadable: [String]) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        var records: [MoveRecord] = [], unreadable: [String] = []
        for name in names {
            let url = folder.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(MoveRecord.self, from: data) {
                records.append(record)
            } else {
                unreadable.append(url.path)
            }
        }
        return (records, unreadable)
    }
}

/// Why a move stopped, in words for the user. The agent goes on where it was.
struct MoveFailure: Error, Equatable, CustomStringConvertible {
    var why: String
    /// The user said stop, so nobody has to be told.
    var login: MoveLogin?
    var isCancel = false
    init(_ why: String, isCancel: Bool = false) { (self.why, self.isCancel) = (why, isCancel) }
    var description: String { why }

    /// A reason as a sentence of its own. A path it begins with stays as it is.
    static func sentence(_ why: String) -> String {
        let isPath = why.prefix { $0 != " " }.contains { "/.~".contains($0) }
        return (isPath ? why : why.prefix(1).uppercased() + why.dropFirst()) + "."
    }
}
