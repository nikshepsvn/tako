import Foundation

enum SessionKind: String, Codable, CaseIterable, Identifiable {
    case claude, codex, agy, shell, server, browser

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agy: return "Antigravity"
        case .shell: return "Shell"
        case .server: return "Server"
        case .browser: return "Browser"
        }
    }

    var badge: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .agy: return "agy"
        case .shell: return "sh"
        case .server: return "srv"
        case .browser: return "web"
        }
    }

    var isAgent: Bool { self == .claude || self == .codex || self == .agy }
}

/// What a session is doing. Liveness, turn status, and pending user requests collapse into one
/// value here because the sidebar shows one; `source` records which signal set it.
enum AgentState: Equatable {
    case starting
    case working
    case needsInput(String)
    case idle
    case failed(String)
    case exited(Int)
    case running   // shells and servers with a live process

    var key: String {
        switch self {
        case .starting: return "starting"
        case .working: return "working"
        case .needsInput: return "needs-input"
        case .idle: return "idle"
        case .failed: return "failed"
        case .exited: return "exited"
        case .running: return "running"
        }
    }

    var detail: String? {
        switch self {
        case .needsInput(let reason): return reason
        case .failed(let reason): return reason
        case .exited(let code): return "exit \(code)"
        default: return nil
        }
    }

    var needsAttention: Bool {
        if case .needsInput = self { return true }
        return false
    }

    /// Sort order for sidebar groups: what needs you first.
    var groupRank: Int {
        switch self {
        case .needsInput: return 0
        case .failed: return 1
        case .working, .starting: return 2
        case .idle: return 3
        case .running: return 4
        case .exited: return 5
        }
    }

    var groupTitle: String {
        switch self {
        case .needsInput: return "Needs you"
        case .failed: return "Failed"
        case .working, .starting: return "Working"
        case .idle: return "Idle"
        case .running: return "Running"
        case .exited: return "Exited"
        }
    }
}

/// Who chose a terminal's label. Agents may rename terminals that weren't named by the user.
enum LabelSource: String, Codable {
    case user, auto, agent
}

/// What a session was for and how it ended, kept so it can be found and reopened later.
struct SessionMemory: Codable, Equatable {
    /// The task it was started with (the first one).
    var task: String?
    /// Last state change while it was open.
    var lastActiveAt: Date?
    var closedAt: Date?
    /// `AgentState` phrase at close, with its detail: "Idle", "Needs you: …".
    var finalState: String?
    /// The last few timeline entries (at most 8), oldest first, one line each.
    var events: [String]?
}

/// Everything needed to (re)create a session. Persisted across app restarts.
struct LaunchSpec: Codable, Identifiable, Equatable {
    var id: UUID
    var label: String
    /// Nil in specs saved before label sources existed; treated as user-chosen.
    var labelSource: LabelSource?
    /// Earlier labels, so messages addressed to an old name still arrive.
    var previousLabels: [String]?
    var kind: SessionKind
    var cwd: String
    /// Server/shell: the command to run. Agents: extra CLI arguments.
    var command: String?
    /// Only for an interactive cloud sign-in. Omitted from CodingKeys so restore never starts another login.
    var cloudLoginScript: String?
    /// Claude session id or Codex thread id, learned from hooks; enables resume after restart.
    var agentSessionId: String?
    /// Last known one-line summary, so rows aren't blank after a restart.
    var summary: String?
    /// Set when Tako created a dedicated worktree for this session.
    var worktreeBranch: String?
    /// Claude's native worktree name (`claude --worktree <name>`); the worktree lives at
    /// `<repo>/.claude/worktrees/<name>` while `cwd` stays the repo root.
    var worktreeName: String?
    /// The branch the worktree was cut from, for diffs and merges.
    var baseBranch: String?
    /// Port reserved for this workspace's dev server ($PORT).
    var port: Int?
    /// Worktree agents: the ten-port range it owns (`PortSlots`), kept across restarts.
    var portSlot: Int?
    /// Browser: the page it shows, kept current so it reopens there.
    var url: String?
    /// Browser: the agent it belongs to. Its tools act on this browser by default.
    /// Server: the agent whose workspace dev server it is; it closes with that agent.
    var owner: UUID?
    /// Server: the agent that asked for it with start_server, which may stop it. Unlike `owner`,
    /// it outlives that agent.
    var startedBy: UUID?
    /// Parked on the shelf instead of taking a tile in split and grid.
    var minimized: Bool?
    /// Agents: which Claude/Codex account it runs on, "default" included. Nil before launch means
    /// not chosen yet; in specs saved by older versions it means the default account.
    var account: String?
    /// A shell opened to sign an account in: which kind of account `account` names.
    var accountKind: SessionKind?
    /// Agents: permission mode, model and effort chosen at launch.
    var options: AgentOptions?
    /// Claude: start as a fork of this conversation (`--resume <id> --fork-session`).
    var forkOf: String?
    /// Agents started together on one task share a race id, so the best result can be picked.
    var race: UUID?
    /// The agent behind the sidebar's box: it starts, arranges and closes the other sessions.
    var sumi: Bool?
    /// What it was for and how it ended. Nil in specs saved before sessions remembered.
    var memory: SessionMemory?
    /// Agents: asleep (CLI quit to free memory), so a restore leaves it asleep instead of relaunching.
    var asleep: Bool?
    /// Agents: runs on the project's cloud box (true) or this Mac (false), decided when it is
    /// created and kept from then on. Nil: not decided yet, or saved before the choice existed,
    /// which is this Mac.
    var cloud: Bool?
    /// Cloud agents: the box it was given (`BoxPlacing`), by its key in `boxes.json`. Nil: the project's first.
    var cloudBox: String?
    /// Moved agents keep approved project env files in a per-session RAM folder.
    var sessionEnv: Bool?
    var returnedConversation: ReturnedConversation?
    /// A browser of an agent on a box, which opens only behind its fence (CloudBrowserPage). Not
    /// `cloud`: that is the folder's setting, and the user's own browsers in it get it too.
    var fenced: Bool?
    /// Agents another agent started: whom the result goes back to (SessionStore+DelegatedResult).
    var delegatedBy: Delegator?
    /// A local Claude that works in the user's Chrome for this cloud agent (ChromeHelpers). Never saved.
    var chromeHelperFor: UUID?

    /// Agents: when to tell it to carry on after a usage limit, as the user asked.
    var resumeAt: Date?

    /// `sumi` keeps its old saved name, so sessions.json from before the rename still loads.
    enum CodingKeys: String, CodingKey {
        case id, label, labelSource, previousLabels, kind, cwd, command, agentSessionId, summary
        case worktreeBranch, worktreeName, baseBranch, port, portSlot, url, owner, startedBy, minimized
        case account, accountKind, options, forkOf, race, memory, asleep, cloud, cloudBox, sessionEnv, returnedConversation, fenced, delegatedBy, chromeHelperFor, resumeAt, createdAt
        case sumi = "organizer"
    }

    /// Runs on a cloud box. Never Sumi, which drives the user's own sessions.
    var isCloud: Bool { kind.isAgent && sumi != true && cloud == true }

    /// Where the agent's files actually live. A cloud agent's own worktree exists only on its
    /// box: the path is the same under the project, and on this Mac names nothing.
    var workPath: String {
        if isCloud, let folder = CloudTransport.worktreeFolder(for: self) {
            return (expandTilde(cwd) as NSString).appendingPathComponent(folder)
        }
        if let worktreeName { return (expandTilde(cwd) as NSString).appendingPathComponent(".claude/worktrees/\(worktreeName)") }
        return expandTilde(cwd)
    }
    var createdAt: Date

    /// The session has a worktree of its own, on this Mac or on its box.
    var hasOwnWorktree: Bool { worktreeBranch != nil || worktreeName != nil }
    /// Tako or Claude made a dedicated worktree for this session, on this Mac.
    var isWorktree: Bool { !isCloud && hasOwnWorktree }

    var agentMayRename: Bool { (labelSource ?? .user) != .user }

    /// Agents without a conversation id reopen as a fresh agent in the same folder.
    var canResume: Bool { agentSessionId != nil }

    init(label: String, kind: SessionKind, cwd: String, command: String? = nil) {
        self.id = UUID()
        self.label = normalizeLabel(label)
        self.labelSource = self.label.isEmpty ? .auto : .user
        self.kind = kind
        self.cwd = cwd
        self.command = command?.isEmpty == true ? nil : command
        self.agentSessionId = nil
        self.createdAt = Date()
    }
}
