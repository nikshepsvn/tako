import Foundation

// Minimal stand-ins for the Tako app types Bridge.swift and RemoteAgentConfig.swift touch,
// so the real HookServer, Bridge and MCP core can run outside Xcode.

enum EventLog {
    nonisolated(unsafe) static var lines: [String] = []
    static func record(_ kind: String, session: String? = nil, _ text: String, fields: [String: Any] = [:]) {
        lines.append("\(kind): \(text) \(fields)")
    }
}

enum ControlServer { typealias Reply = @Sendable (ControlResponse) -> Void }

enum CallerIdentity: Sendable, Equatable { case session(String), detachedInside, external, unknown }

enum AgentBrowser { nonisolated(unsafe) static var agentsMayUseOutsideChrome = false }

/// Answers with the task it was given: what AskChrome hands over and passes back.
@MainActor final class ChromeHelpers {
    enum Outcome { case answered(String), failed(String) }
    func ask(_ agent: TerminalSession, _ task: String, done: @escaping (Outcome) -> Void) {
        done(task.isEmpty ? .failed("no task") : .answered("@\(agent.label) asked: \(task)"))
    }
}

enum SessionKind: String { case claude, codex, shell, server
    var isAgent: Bool { self == .claude || self == .codex }
    var displayName: String { rawValue }
}

struct Spec { var workPath: String; var previousLabels: [String]?; var delegatedBy: Delegator? }

/// Nobody here was started by another agent.
struct Delegator {
    let session: UUID
    static let deepest = 2
    static func depth(of spec: Spec) -> Int { spec.delegatedBy == nil ? 0 : 1 }
}

enum HelperPlace: String { case mac, cloud }

final class TerminalSession {
    var boxPorts: [BoxPort] = []
    let id: UUID; let label: String; let kind: SessionKind; var spec: Spec; var isSumi = false
    init(id: UUID = UUID(), label: String, kind: SessionKind, cwd: String) {
        self.id = id; self.label = label; self.kind = kind; spec = Spec(workPath: cwd)
    }
}

@MainActor final class SessionStore {
    var sessions: [TerminalSession] = []
    let chromeHelpers = ChromeHelpers()
    nonisolated(unsafe) static var channelsEnabled = true
    /// What each control request looked like, as the handler saw it.
    var received: [(ControlRequest, CallerIdentity)] = []
    var inbox: [UUID: [(String, String)]] = [:]
    var waiters: [UUID: ControlServer.Reply] = [:]
    var acked: [String] = []
    var pendingPermission: ControlServer.Reply?
    var nextID = 0

    func session(forEnvironmentID id: String?) -> TerminalSession? {
        guard let id, let uuid = UUID(uuidString: id) else { return nil }
        return sessions.first { $0.id == uuid }
    }
    func subscribeChannel(_ session: TerminalSession, acks: [String]? = nil, reply: @escaping ControlServer.Reply) {
        acked += acks ?? []
        if let queued = inbox.removeValue(forKey: session.id), !queued.isEmpty {
            var response = ControlResponse.success(); response.messages = queued.map(\.1); response.messageIDs = queued.map(\.0)
            return reply(response)
        }
        waiters.removeValue(forKey: session.id)?(.success())
        waiters[session.id] = reply
    }
    func push(_ text: String, to session: TerminalSession) {
        nextID += 1
        let message = ("c\(nextID)", text)
        if let waiter = waiters.removeValue(forKey: session.id) {
            var response = ControlResponse.success(); response.messages = [text]; response.messageIDs = [message.0]
            waiter(response)
        } else { inbox[session.id, default: []].append(message) }
    }
}

@MainActor struct ControlHandler {
    let store: SessionStore
    let caller: CallerIdentity
    func handle(_ request: ControlRequest, reply: @escaping ControlServer.Reply) {
        store.received.append((request, caller))
        switch request.cmd {
        case .list:
            var response = ControlResponse.success()
            response.sessions = store.sessions.map {
                SessionInfo(id: $0.id.uuidString, label: $0.label, kind: $0.kind.rawValue, state: "idle", cwd: $0.spec.workPath,
                            ports: [], unread: false, labelSource: "auto")
            }
            reply(response)
        case .status: reply(.success(text: "status set: \(request.text ?? "")"))
        case .permission: store.pendingPermission = reply
        default: reply(.success(text: "handled \(request.cmd.rawValue)"))
        }
    }
}

enum AgentIntegration {
    static func json(_ object: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - The browser: the real server and tools, over a browser that only repeats what it is asked.

@MainActor final class CloudBrowsers {
    static let shared = CloudBrowsers()
    nonisolated static let isOn = true
    var store: SessionStore?
}

extension CloudBrowserServer {
    static let shared = CloudBrowserServer { StubBrowser(agent: $0) }
}

struct StubBrowser: CloudBrowserHost {
    let agent: UUID
    private var tab: CloudBrowserTab { CloudBrowserTab(id: agent, target: .init(tab: "T", page: "P"), url: "about:blank") }
    func tabs() async -> Result<[CloudBrowserTab], MCPToolError> { .success([tab]) }
    func open(_ url: String) async -> Result<CloudBrowserTab, MCPToolError> { .failure(MCPToolError(message: "one page only")) }
    func close(_ tab: CloudBrowserTab) async {}
    func note(tool: String, on tab: CloudBrowserTab) async {}
    func refused(since: Date) async -> [String] { [] }
    func startHelper(_ tabs: [CloudBrowserTab]) async -> Result<any CloudBrowserTooling, MCPToolError> { .success(StubTooling(agent: agent)) }
}

final class StubTooling: CloudBrowserTooling, @unchecked Sendable {
    let agent: UUID
    let isRunning = true
    private(set) var marked: DevToolsGate.Tab?
    init(agent: UUID) { self.agent = agent }
    func call(_ tool: String, _ arguments: [String: Any], seconds: Double) async throws -> [String: Any] {
        if tool == "list_pages" { return CloudBrowserAgent.text("1: about:blank") }
        if tool == "evaluate_script" { marked = .init(tab: "T", page: "P") }
        // Longer than a call may answer.
        return CloudBrowserAgent.text("\(tool) for \(agent) " + String(repeating: "line of a page\n", count: 20_000))
    }
    func add(_ tab: DevToolsGate.Tab) {}
    func remove(_ tab: DevToolsGate.Tab) {}
    func watch(for text: String) { marked = nil }
    func takeDialogs() -> [String] { [] }
    func stop() {}
}
