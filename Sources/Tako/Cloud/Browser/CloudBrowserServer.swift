import Foundation

/// The browser tools of every cloud agent: `POST /browser` on the bridge, an MCP server of its own
/// beside Tako's, so its tools have the names local agents know (mcp__browser__…). Listing them
/// starts nothing; an agent's first call opens its browser and starts its helper.
final class CloudBrowserServer: @unchecked Sendable {
    /// Helpers (about 80 MB each) running at once, and how long an unused one stays.
    static let maxHelpers = 12
    static let idleSeconds: TimeInterval = 300

    private let host: @Sendable (UUID) -> any CloudBrowserHost
    private let lock = NSLock()
    private var agents: [UUID: CloudBrowserAgent] = [:]

    init(host: @escaping @Sendable (UUID) -> any CloudBrowserHost) { self.host = host }

    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    /// The answer to one JSON-RPC request; nil when it needs none.
    func answer(_ message: [String: Any], agent id: UUID) async -> [String: Any]? {
        guard let request = message["id"], let method = message["method"] as? String else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        var reply: [String: Any] = ["jsonrpc": "2.0", "id": request]
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String
            reply["result"] = ["protocolVersion": asked.flatMap { Self.versions.contains($0) ? $0 : nil } ?? Self.versions[0],
                               "capabilities": ["tools": [String: Any]()], "serverInfo": ["name": "browser", "version": "1"],
                               "instructions": CloudBrowserTools.instructions]
        case "tools/list": reply["result"] = ["tools": CloudBrowserTools.list]
        case "ping": reply["result"] = [String: Any]()
        case "tools/call":
            nonisolated(unsafe) let call = params
            nonisolated(unsafe) let result = await self.agent(id).call(call)
            reply["result"] = result
            await keepWithinLimit(except: id)
        default: reply["error"] = ["code": -32601, "message": "Method not found: \(method.prefix(60))"]
        }
        return reply
    }

    private func agent(_ id: UUID) -> CloudBrowserAgent {
        lock.withLock {
            if let known = agents[id] { return known }
            let agent = CloudBrowserAgent(host: host(id))
            agents[id] = agent
            return agent
        }
    }

    private func keepWithinLimit(except id: UUID) async {
        var running: [(agent: CloudBrowserAgent, used: Date)] = []
        for (other, agent) in lock.withLock({ agents }) where other != id {
            if await agent.hasHelper { running.append((agent, await agent.lastUsed)) }
        }
        guard running.count >= Self.maxHelpers else { return }
        for (agent, _) in running.sorted(by: { $0.used < $1.used }).prefix(running.count - Self.maxHelpers + 1) where await !agent.isBusy { await agent.stopHelper() }
    }

    /// Stops what closed agents left and what nobody has used for a while.
    func tidy(open: Set<UUID>, now: Date = Date()) async {
        let gone = lock.withLock { () -> [CloudBrowserAgent] in
            defer { agents = agents.filter { open.contains($0.key) } }
            return agents.filter { !open.contains($0.key) }.map(\.value)
        }
        for agent in gone { await agent.stopHelper() }
        for agent in lock.withLock({ Array(agents.values) }) where await !agent.isBusy {
            if now.timeIntervalSince(await agent.lastUsed) > Self.idleSeconds { await agent.stopHelper() }
        }
    }
}
