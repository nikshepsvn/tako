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

    var project: CloudProject { CloudProject(root: projectRoot, name: projectName, box: box ?? 1) }
    var hasSwitched: Bool { step == .switched && new != nil }
    /// Where the agent lives by this record.
    var home: LaunchSpec { hasSwitched ? new ?? old : old }
    /// The box may still have a copy that isn't the agent, running or on its way.
    var leavesCopyOnBox: Bool { direction == .toBox ? !hasSwitched && step >= .sending : hasSwitched }
    /// The agent goes on there, and beside it may lie what the move had packed.
    var leavesParcelOnBox: Bool { direction == .toMac && !hasSwitched && step >= .packing }
}

extension LaunchSpec {
    /// This session where `place` is. Everything else about it, such as a new name, stays its own.
    func living(at place: LaunchSpec) -> LaunchSpec {
        var spec = self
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
    var isCancel = false
    init(_ why: String, isCancel: Bool = false) { (self.why, self.isCancel) = (why, isCancel) }
    var description: String { why }

    /// A reason as a sentence of its own. A path it begins with stays as it is.
    static func sentence(_ why: String) -> String {
        let isPath = why.prefix { $0 != " " }.contains { "/.~".contains($0) }
        return (isPath ? why : why.prefix(1).uppercased() + why.dropFirst()) + "."
    }
}
