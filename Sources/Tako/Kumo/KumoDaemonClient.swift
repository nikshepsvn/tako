import Foundation

// MARK: - Live Transcript & Streaming Models for Stage 3 Native Kumo Cockpit

struct KumoToolBadge: Identifiable, Equatable {
    let id = UUID()
    let name: String
    var done: Bool
    var ok: Bool
}

enum KumoChatEntry: Identifiable, Equatable {
    case user(id: UUID = UUID(), route: String, text: String)
    case handoff(id: UUID = UUID(), capsuleId: String, from: String, to: String)
    case assistant(
        id: UUID = UUID(),
        engine: String,
        model: String,
        text: String,
        thinking: String,
        tools: [KumoToolBadge],
        durationMs: Int,
        cachePct: Double,
        wasWarm: Bool
    )
    case notice(id: UUID = UUID(), text: String, isError: Bool)

    var id: UUID {
        switch self {
        case .user(let id, _, _): return id
        case .handoff(let id, _, _, _): return id
        case .assistant(let id, _, _, _, _, _, _, _, _): return id
        case .notice(let id, _, _): return id
        }
    }
}

struct KumoInFlight: Equatable {
    var route: String
    var startedAt: Date
    var text: String = ""
    var thinking: String = ""
    var tools: [KumoToolBadge] = []
}

/// Persistent headless `kumo serve` JSON-RPC 2.0 client powering Tako's native SwiftUI Kumo
/// Cockpit (Stage 3). Manages one warm daemon per workspace folder, streams real-time text,
/// reasoning, tool calls, BLAKE3 handoffs, and Brain updates, and cleans up on shutdown.
@MainActor
final class KumoDaemonClient: ObservableObject {
    static let shared = KumoDaemonClient()

    @Published private(set) var folder: String = ""
    @Published private(set) var connected = false
    @Published private(set) var binaryMissing = false
    @Published private(set) var mcpUrl: String?
    @Published private(set) var quotas: [KumoPoolQuota] = []
    @Published private(set) var agents: [KumoAgentRecord] = []
    @Published private(set) var claims: [KumoClaim] = []
    @Published private(set) var deadEnds: [KumoDeadEnd] = []
    @Published private(set) var warmEngines: [String] = []
    @Published private(set) var entries: [KumoChatEntry] = []
    @Published private(set) var inflight: KumoInFlight?
    @Published private(set) var lastError: String?

    @Published var selectedModel: String = "auto"
    @Published var selectedEffort: String = "high"
    @Published var readOnly: Bool = false

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var nextId: Int = 1
    private var pending: [Int: (Result<[String: Any], Error>) -> Void] = [:]
    private var readTask: Task<Void, Never>?

    private init() {}

    /// Connects or switches the headless `kumo serve` daemon to `workspaceFolder`.
    func attach(to workspaceFolder: String) {
        let normalized = (expandTilde(workspaceFolder) as NSString).standardizingPath
        if folder == normalized, process?.isRunning == true { return }
        stop()
        folder = normalized
        lastError = nil

        // Instant zero-latency Brain load from SQLite while daemon boots
        let initial = KumoBrainBridge.readBrainSummaryDirect(for: normalized)
        claims = initial.claims
        deadEnds = initial.deadEnds
        agents = initial.agents

        guard let bin = KumoAdapter.binaryPath() else {
            binaryMissing = true
            connected = false
            return
        }
        binaryMissing = false

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        var args: [String] = []
        if let kumoDir = KumoBrainBridge.kumoDirectory(for: normalized) {
            args += ["--kumo-dir", kumoDir.path]
        }
        args.append("serve")
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: normalized)

        var env = ProcessInfo.processInfo.environment
        let homeBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        env["PATH"] = "\(homeBin):/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            lastError = "Failed to start kumo serve: \(error.localizedDescription)"
            connected = false
            return
        }

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        startReader(outPipe)
    }

    func stop() {
        readTask?.cancel()
        readTask = nil
        if let proc = process, proc.isRunning {
            sendRaw(["jsonrpc": "2.0", "id": nextId, "method": "shutdown", "params": [:]])
            proc.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        connected = false
        inflight = nil
        for (_, cb) in pending {
            cb(.failure(NSError(domain: "KumoDaemon", code: -1, userInfo: [NSLocalizedDescriptionKey: "Disconnected"])))
        }
        pending.removeAll()
    }

    // MARK: - Actions

    func refreshStatus() {
        call("status", params: [:]) { [weak self] result in
            guard let self else { return }
            if case .success(let dict) = result {
                self.applyStatusDict(dict)
            }
        }
    }

    func refreshQuotas() {
        call("quotas", params: [:]) { [weak self] result in
            guard let self else { return }
            if case .success(let dict) = result, let q = Self.decodeArray(dict["quotas"], as: KumoPoolQuota.self) {
                self.quotas = q
            }
        }
    }

    func sendPrompt(_ rawText: String, asSwarm: Bool = false) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, inflight == nil else { return }
        if process?.isRunning != true, !folder.isEmpty { attach(to: folder) }

        let routeTag = asSwarm ? "/swarm" : "@\(selectedModel)"
        entries.append(.user(route: routeTag, text: trimmed))
        inflight = KumoInFlight(route: asSwarm ? "swarm (\(selectedModel))" : selectedModel, startedAt: Date())
        lastError = nil

        let method = asSwarm ? "swarm" : "send"
        let params: [String: Any] = [
            "prompt": trimmed,
            "goal": trimmed,
            "model": selectedModel,
            "effort": selectedEffort,
            "read_only": readOnly,
        ]
        call(method, params: params) { [weak self] result in
            guard let self else { return }
            let finished = self.inflight
            self.inflight = nil
            switch result {
            case .success(let dict):
                let engine = dict["engine"] as? String ?? "kumo"
                let model = dict["model"] as? String ?? self.selectedModel
                let text = dict["text"] as? String ?? ""
                let durationMs = dict["duration_ms"] as? Int ?? 0
                let cachePct = dict["cache_pct"] as? Double ?? 0
                let wasWarm = dict["was_warm"] as? Bool ?? false
                let tools = (finished?.tools ?? []).map { KumoToolBadge(name: $0.name, done: true, ok: $0.ok) }
                self.entries.append(.assistant(
                    engine: engine,
                    model: model,
                    text: text,
                    thinking: finished?.thinking ?? "",
                    tools: tools,
                    durationMs: durationMs,
                    cachePct: cachePct,
                    wasWarm: wasWarm))
                self.refreshStatus()
            case .failure(let err):
                self.lastError = err.localizedDescription
                self.entries.append(.notice(text: err.localizedDescription, isError: true))
            }
        }
    }

    func runAudit(target: String = "git-diff") {
        guard inflight == nil else { return }
        if process?.isRunning != true, !folder.isEmpty { attach(to: folder) }
        entries.append(.user(route: "/audit", text: target))
        inflight = KumoInFlight(
            route: "audit panel (astra + neon + claude)",
            startedAt: Date(),
            thinking: "Running fresh zero-context add-only cross-family review…",
            tools: [KumoToolBadge(name: "cross-family audit", done: false, ok: true)])

        call("audit", params: ["target": target, "timeout_secs": 150]) { [weak self] result in
            guard let self else { return }
            self.inflight = nil
            switch result {
            case .success(let dict):
                let passes = dict["passes"] as? [[String: Any]] ?? []
                let md = passes.map { p -> String in
                    let eng = p["engine"] as? String ?? "reviewer"
                    let mdl = p["model"] as? String ?? ""
                    let ms = p["duration_ms"] as? Int ?? 0
                    let body = p["findings"] as? String ?? ""
                    return "### \(eng) (\(mdl)) · \(String(format: "%.1fs", Double(ms) / 1000.0))\n\n\(body)"
                }.joined(separator: "\n\n---\n\n")
                self.entries.append(.assistant(
                    engine: "audit-panel",
                    model: "astra + neon + claude",
                    text: md.isEmpty ? "No findings returned." : md,
                    thinking: "",
                    tools: [KumoToolBadge(name: "cross-family audit", done: true, ok: true)],
                    durationMs: 0,
                    cachePct: 0,
                    wasWarm: false))
            case .failure(let err):
                self.entries.append(.notice(text: "Audit failed: \(err.localizedDescription)", isError: true))
            }
        }
    }

    func runResearch(_ question: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, inflight == nil else { return }
        if process?.isRunning != true, !folder.isEmpty { attach(to: folder) }
        entries.append(.user(route: "/research", text: q))
        inflight = KumoInFlight(
            route: "research swarm (astra + neon + claude)",
            startedAt: Date(),
            thinking: "Running parallel orthogonal gather + fresh-context synthesis + audit…",
            tools: [
                KumoToolBadge(name: "astra gather", done: false, ok: true),
                KumoToolBadge(name: "neon gather", done: false, ok: true),
                KumoToolBadge(name: "claude gather", done: false, ok: true),
            ])
        call("research", params: ["question": q, "timeout_secs": 180]) { [weak self] result in
            guard let self else { return }
            self.inflight = nil
            switch result {
            case .success(let dict):
                let md = dict["report_md"] as? String ?? ""
                let ms = dict["elapsed_ms"] as? Int ?? 0
                self.entries.append(.assistant(
                    engine: "research",
                    model: "astra + neon + claude",
                    text: md,
                    thinking: "",
                    tools: [KumoToolBadge(name: "3-vendor research + audit", done: true, ok: true)],
                    durationMs: ms,
                    cachePct: 0,
                    wasWarm: false))
                self.refreshStatus()
            case .failure(let err):
                self.entries.append(.notice(text: "Research failed: \(err.localizedDescription)", isError: true))
            }
        }
    }

    func commitBrain(kind: String, subject: String, content: String, failureMode: String = "ruled out") {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        call("brain/commit", params: [
            "kind": kind,
            "subject_key": subject,
            "content": trimmed,
            "failure_mode": failureMode,
            "agent": "/root/tako",
        ]) { [weak self] result in
            guard let self else { return }
            if case .success = result {
                self.refreshStatus()
            } else if case .failure(let err) = result {
                self.lastError = err.localizedDescription
            }
        }
    }

    func restartCleanContext() {
        call("restart", params: [:]) { [weak self] _ in
            guard let self else { return }
            self.warmEngines = []
            self.entries.append(.notice(text: "Clean context restart complete (BLAKE3 capsule saved; files & Brain intact).", isError: false))
            self.refreshStatus()
        }
    }

    // MARK: - JSON-RPC Transport

    private func call(_ method: String, params: [String: Any], completion: @escaping @MainActor (Result<[String: Any], Error>) -> Void) {
        let id = nextId
        nextId += 1
        pending[id] = completion
        sendRaw(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func sendRaw(_ obj: [String: Any]) {
        guard let pipe = stdinPipe,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        if let bytes = line.data(using: .utf8) {
            try? pipe.fileHandleForWriting.write(contentsOf: bytes)
        }
    }

    private func startReader(_ pipe: Pipe) {
        let handle = pipe.fileHandleForReading
        readTask = Task.detached(priority: .userInitiated) { [weak self] in
            var buffer = Data()
            while !Task.isCancelled {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    guard !lineData.isEmpty else { continue }
                    await self?.handleWireLine(lineData)
                }
            }
            await MainActor.run { [weak self] in
                self?.connected = false
            }
        }
    }

    private func handleWireLine(_ lineData: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { return }
        handleWireMessage(obj)
    }

    private func handleWireMessage(_ obj: [String: Any]) {
        if let method = obj["method"] as? String {
            let params = obj["params"] as? [String: Any] ?? [:]
            switch method {
            case "kumo/ready":
                connected = true
                mcpUrl = params["mcp_url"] as? String
                if let q = Self.decodeArray(params["quotas"], as: KumoPoolQuota.self) {
                    quotas = q
                }
                refreshStatus()
            case "brain/updated":
                if let c = Self.decodeArray(params["claims"], as: KumoClaim.self) { claims = c }
                if let d = Self.decodeArray(params["dead_ends"], as: KumoDeadEnd.self) { deadEnds = d }
                if let a = Self.decodeArray(params["agents"], as: KumoAgentRecord.self) { agents = a }
            case "stream/handoff":
                let cap = params["capsule_id"] as? String ?? "capsule"
                let from = params["from"] as? String ?? ""
                let to = params["to"] as? String ?? ""
                entries.append(.handoff(capsuleId: cap, from: from, to: to))
            case "stream/event":
                if let ev = params["event"] as? [String: Any], var cur = inflight {
                    let kind = ev["kind"] as? String ?? ""
                    switch kind {
                    case "text":
                        cur.text += ev["delta"] as? String ?? ""
                    case "thinking":
                        cur.thinking += ev["delta"] as? String ?? ""
                    case "tool_start":
                        let name = ev["name"] as? String ?? "tool"
                        let detail = ev["detail"] as? String ?? ""
                        let label = detail.isEmpty ? name : "\(name) \(detail)"
                        cur.tools.append(KumoToolBadge(name: label, done: false, ok: true))
                    case "tool_done":
                        let name = ev["name"] as? String ?? ""
                        let ok = ev["ok"] as? Bool ?? true
                        if let idx = cur.tools.lastIndex(where: { !$0.done && ($0.name.contains(name) || name.isEmpty) }) {
                            cur.tools[idx].done = true
                            cur.tools[idx].ok = ok
                        }
                    default: break
                    }
                    inflight = cur
                }
            default: break
            }
            return
        }

        if let id = obj["id"] as? Int, let cb = pending.removeValue(forKey: id) {
            if let err = obj["error"] as? [String: Any] {
                let msg = err["message"] as? String ?? "kumo serve error"
                cb(.failure(NSError(domain: "KumoDaemon", code: -32000, userInfo: [NSLocalizedDescriptionKey: msg])))
            } else {
                let res = obj["result"] as? [String: Any] ?? [:]
                cb(.success(res))
            }
        }
    }

    private func applyStatusDict(_ dict: [String: Any]) {
        if let q = Self.decodeArray(dict["quotas"], as: KumoPoolQuota.self) { quotas = q }
        if let a = Self.decodeArray(dict["agents"], as: KumoAgentRecord.self) { agents = a }
        if let c = Self.decodeArray(dict["claims"], as: KumoClaim.self) { claims = c }
        if let d = Self.decodeArray(dict["dead_ends"], as: KumoDeadEnd.self) { deadEnds = d }
        if let w = dict["warm_engines"] as? [String] { warmEngines = w }
        if let u = dict["mcp_url"] as? String { mcpUrl = u }
    }

    private static func decodeArray<T: Decodable>(_ raw: Any?, as type: T.Type) -> [T]? {
        guard let raw, let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? JSONDecoder().decode([T].self, from: data)
    }
}
