import Foundation

/// What a cloud agent may do over the bridge, in one place and closed by default: it sees and
/// reaches the cloud agents of its own project, and nothing that lives on the Mac. A box runs
/// whatever its repository and packages bring along, so it is trusted less than a local agent.
@MainActor
struct BridgeScope {
    /// The only tools a cloud agent is offered or may call. A new tool stays out until it is
    /// added here. agent_changes is out because it reads the Mac's checkout, not the box's.
    /// `ask_chrome` is apart: it reaches no terminal, and only the user turns it on (AskChrome).
    nonisolated static let tools: Set<String> = [
        "list_terminals", "send_message", "read_terminal", "wait_for", "set_status", "rename_terminal", "notify_user",
    ]

    /// Longest name and text a box may set or send on.
    nonisolated static let maxLabel = 60, maxText = 20_000

    let store: SessionStore
    let caller: TerminalSession

    /// The cloud sessions of the caller's project, itself included.
    var visible: [TerminalSession] {
        guard let project = CloudRegistry.project(of: caller.id) else { return [] }
        return store.sessions.filter { !$0.isSumi && $0.kind.isAgent && CloudRegistry.project(of: $0.id) == project }
    }

    /// The tool result for a call a cloud agent may not make, or nil when it may.
    nonisolated static func refusal(_ message: [String: Any]) -> [String: Any]? {
        guard message["method"] as? String == "tools/call", let id = message["id"] else { return nil }
        let name = (message["params"] as? [String: Any])?["name"] as? String ?? ""
        guard !tools.contains(name) else { return nil }
        let text = mcpToolNames.contains(name)
            ? "\(name) isn't available to agents on a cloud box: it works on the user's Mac, not here"
            : "unknown tool: \(String(name.prefix(maxLabel)))"
        return ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]], "isError": true]]
    }

    nonisolated private static let mcpToolNames = Set(mcpToolList(isSumi: false).compactMap { $0["name"] as? String })

    /// The request as the caller may make it, its targets pinned to sessions it can see; or the
    /// reply that refuses it.
    func scoped(_ request: ControlRequest) -> Result<ControlRequest, Refusal> {
        var request = request
        request.text = request.text.map { String($0.prefix(Self.maxText)) }
        switch request.cmd {
        case .list, .status, .notify:
            request.target = nil
            request.targets = nil
        case .rename:
            request.target = nil
            request.targets = nil
            request.label = request.label.map { String($0.prefix(Self.maxLabel)) }
        case .send, .read, .wait:
            // A pattern is run over output on the main thread, and a hostile one never ends.
            if request.pattern?.isEmpty == false { return .failure(Refusal("pattern isn't available on a cloud box; wait with until")) }
            do {
                request.target = try request.target.map(pin)
                request.targets = try request.targets?.map(pin)
                // Without one, the handler would answer with every terminal's name.
                if request.target == nil, request.targets?.isEmpty ?? true { throw unknown(nil) }
            } catch let error as Refusal {
                return .failure(error)
            } catch {
                return .failure(Refusal("failed"))
            }
        default:
            return .failure(Refusal("not available on a cloud box"))
        }
        return .success(request)
    }

    /// What the reply may tell the caller about the others.
    func filtered(_ response: ControlResponse, for request: ControlRequest) -> ControlResponse {
        var response = response
        let ids = Set(visible.map(\.id.uuidString))
        response.sessions = response.sessions?.filter { ids.contains($0.id) }.map { info in
            var info = info
            info.conflicts = nil
            info.claims = nil
            info.delegation = nil
            // Its own numbers, not those they have on the Mac.
            info.ports = info.ports.map { ForwardedPorts.entry($0)?.remote ?? $0 }
            return info
        }
        // The reason names whoever holds the label, which may be a session it can't see.
        if request.cmd == .rename, !response.ok { response.error = "that name can't be used; try another, or keep yours" }
        return response
    }

    struct Refusal: Error { let message: String; init(_ message: String) { self.message = message } }

    /// `name` (a label or an id) as the id of a session the caller can see. A name it can't see
    /// and one that doesn't exist get the same answer.
    private func pin(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw unknown(nil) }
        let label = normalizeLabel(trimmed), visible = visible
        let match = visible.first { $0.id == UUID(uuidString: trimmed) } ?? visible.first { $0.label == label }
            ?? visible.first { $0.spec.previousLabels?.contains(label) == true }
        guard let match else { throw unknown(label) }
        return match.id.uuidString
    }

    private func unknown(_ label: String?) -> Refusal {
        let known = visible.map { "@" + $0.label }.joined(separator: ", ")
        let problem = label.map { "no terminal named @" + $0.prefix(Self.maxLabel) } ?? "say which terminal"
        return Refusal("\(problem). Known: \(known)")
    }
}
