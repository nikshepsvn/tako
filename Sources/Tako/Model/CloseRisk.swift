import Foundation

/// Why an agent shouldn't be closed yet: it is still busy, or its work can't be shown to be safe.
/// Sumi used to be stopped only by unsaved work in a worktree, so it could close an agent
/// mid-turn, one with subagents running, or one whose files on a cloud box nobody had checked.
struct CloseRisk: Equatable {
    enum Kind: String, CaseIterable { case working, subagents, background, waiting, queued, work, unknownWork }

    /// `things`: what exactly is at risk, so a yes to closing over it covers nothing else. The text
    /// can't serve: it counts minutes and files, which move while the user answers.
    private(set) var reasons: [(kind: Kind, text: String, things: [String])] = []

    static func == (a: CloseRisk, b: CloseRisk) -> Bool {
        a.reasons.map(\.kind) == b.reasons.map(\.kind) && a.reasons.map(\.text) == b.reasons.map(\.text)
    }

    var isEmpty: Bool { reasons.isEmpty }
    var kinds: [Kind] { reasons.map(\.kind) }
    var text: String { reasons.map(\.text).joined(separator: "; ") }

    /// One name for each thing at risk. Losing some of them needs no new yes; another one does.
    var things: [String] { reasons.flatMap { reason in reason.things.map { "\(reason.kind.rawValue)|\($0)" } } }

    mutating func add(_ kind: Kind, _ text: String, _ things: [String] = [""]) { reasons.append((kind, text, things)) }

    /// What git says about the agent's folder. Only a clean answer is safe; not knowing isn't.
    enum Work: Equatable {
        /// `state`: which files and commits, where closing could lose them.
        case safe, atRisk(String, state: String), unknown(String)

        /// Blocking: call it off the main thread.
        static func check(_ spec: LaunchSpec) -> Work {
            // Its files are on the box; this Mac's copy of the folder says nothing about them.
            guard !spec.isCloud else { return .unknown("its files are on a cloud box, which Tako can't check for unsaved work") }
            let path = spec.workPath, place = abbreviateHome(path)
            guard FileManager.default.fileExists(atPath: path) else { return .unknown("its folder \(place) is missing, so unsaved work can't be checked") }
            // Outside a repository there is nothing to commit, and closing deletes no files.
            guard isInRepository(path) else { return .safe }
            guard var risk = WorkAtRisk.evaluate(at: path, base: spec.baseBranch) else {
                return .unknown("git couldn't read \(place), so unsaved work can't be checked")
            }
            guard spec.isWorktree else {
                // A shared folder's commits are the project's, not this agent's to lose.
                risk.unmerged = 0
                risk.baseUnknown = false
                return risk.isEmpty ? .safe : .atRisk("in \(place), \(risk.headline(base: nil)) (the files stay there)", state: "")
            }
            return risk.isEmpty ? .safe : .atRisk(risk.headline(base: spec.baseBranch), state: WorkspaceStatus.read(at: path)?.text ?? "")
        }

        private static func isInRepository(_ path: String) -> Bool {
            var folder = (path as NSString).standardizingPath
            while true {
                if FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent(".git")) { return true }
                let parent = (folder as NSString).deletingLastPathComponent
                if parent == folder || parent.isEmpty { return false }
                folder = parent
            }
        }
    }

    /// Everything known about `session` right now, with git's answer read just before.
    @MainActor
    static func of(_ session: TerminalSession, work: Work, now: Date = Date()) -> CloseRisk {
        var risk = CloseRisk()
        guard session.kind.isAgent else { return risk }
        let since = elapsed(since: session.stateChangedAt, now: now)
        switch session.state {
        case .working: risk.add(.working, "it has been working for \(since)")
        case .starting: risk.add(.working, "it is still starting")
        case .needsInput(let reason): risk.add(.waiting, "it is waiting for an answer: \(reason)", [reason])
        default: break
        }
        let subagents = session.runningSubagents.count
        if subagents > 0 { risk.add(.subagents, "\(subagents) subagent\(subagents == 1 ? " is" : "s are") still running", Array(session.runningSubagents.keys)) }
        if session.backgroundShells > 0, session.state == .idle {
            risk.add(.background, "\(session.backgroundShells) background command\(session.backgroundShells == 1 ? " is" : "s are") still running",
                     (1...session.backgroundShells).map(String.init))
        }
        let queued = session.queue.count
        if queued > 0 { risk.add(.queued, "\(queued) message\(queued == 1 ? " hasn't" : "s haven't") reached it yet", session.queue.map(\.id)) }
        // While something in it still runs, its files change under the user's answer: that yes was
        // to losing whatever this turn makes.
        let changing = !Set(risk.kinds).isDisjoint(with: [.working, .subagents, .background])
        switch work {
        case .safe: break
        case .atRisk(let text, let state): risk.add(.work, text, [changing ? "" : state])
        case .unknown(let text): risk.add(.unknownWork, text, [text])
        }
        return risk
    }
}
