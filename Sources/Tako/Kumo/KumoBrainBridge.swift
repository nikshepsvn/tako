import Foundation
import SQLite3

// MARK: - Data Models (mirroring `kumo status --json` and `kumo serve`)

struct KumoQuotaWindow: Codable, Equatable, Sendable {
    let remaining: Double
    let resetAt: String?

    enum CodingKeys: String, CodingKey {
        case remaining
        case resetAt = "reset_at"
    }
}

struct KumoPoolQuota: Codable, Equatable, Identifiable, Sendable {
    let pool: String
    let fiveHour: KumoQuotaWindow?
    let weekly: KumoQuotaWindow?
    let available: Bool
    let activeWorkers: Int
    let source: String

    var id: String { pool }

    enum CodingKeys: String, CodingKey {
        case pool
        case fiveHour = "five_hour"
        case weekly
        case available
        case activeWorkers = "active_workers"
        case source
    }

    var displayName: String {
        switch pool {
        case "agy_gemini": return "Neon"
        case "agy_claude_3p", "agy_claude3p": return "AGY 3p"
        case "codex": return "Astra"
        case "claude_code": return "Claude"
        default: return pool
        }
    }

    var primaryRemaining: Double? {
        switch pool {
        case "codex": return weekly?.remaining ?? fiveHour?.remaining
        default: return fiveHour?.remaining ?? weekly?.remaining
        }
    }
}

struct KumoClaim: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let subjectKey: String
    let content: String
    let status: String
    let confidence: Double
    let authorAgent: String
    let version: Int
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case subjectKey = "subject_key"
        case content, status, confidence
        case authorAgent = "author_agent"
        case version
        case updatedAt = "updated_at"
    }
}

struct KumoDeadEnd: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let laneId: String
    let hypothesis: String
    let failureMode: String
    let authorAgent: String

    enum CodingKeys: String, CodingKey {
        case id
        case laneId = "lane_id"
        case hypothesis
        case failureMode = "failure_mode"
        case authorAgent = "author_agent"
    }
}

struct KumoAgentRecord: Codable, Equatable, Identifiable, Sendable {
    let agentPath: String
    let engine: String
    let model: String
    let role: String
    let state: String
    let cacheReadTokens: Int64
    let inputTokens: Int64

    var id: String { agentPath }

    enum CodingKeys: String, CodingKey {
        case agentPath = "agent_path"
        case engine, model, role, state
        case cacheReadTokens = "cache_read_tokens"
        case inputTokens = "input_tokens"
    }

    var shortName: String {
        agentPath.hasPrefix("/root/") ? String(agentPath.dropFirst(6)) : agentPath
    }

    var cachePercent: Int? {
        let total = cacheReadTokens + inputTokens
        guard total > 0 else { return nil }
        return Int((Double(cacheReadTokens) / Double(total) * 100.0).rounded())
    }
}

struct KumoStatusResponse: Codable, Equatable, Sendable {
    let kumoDir: String?
    let quotas: [KumoPoolQuota]
    let agents: [KumoAgentRecord]
    let activeClaims: [KumoClaim]
    let deadEnds: [KumoDeadEnd]

    enum CodingKeys: String, CodingKey {
        case kumoDir = "kumo_dir"
        case quotas, agents
        case activeClaims = "active_claims"
        case deadEnds = "dead_ends"
    }
}

// MARK: - Zero-Subprocess Git Common-Dir Resolution & Fast SQLite Bridge

enum KumoBrainBridge {
    /// Mirrors `kumo-core/src/paths.rs` (`resolve_kumo_dir`) so Tako and Kumo always open the
    /// exact same `<git-common-dir>/kumo/brain.db` across main checkouts and worktrees.
    static func kumoDirectory(for folder: String) -> URL? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: expandTilde(folder)).standardizedFileURL
        while true {
            let dotGit = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    return dotGit.appendingPathComponent("kumo", isDirectory: true)
                }
                // Worktree `.git` pointer file: `gitdir: /path/to/.git/worktrees/<name>`
                if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                   let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) {
                    let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    let gitDir = raw.hasPrefix("/")
                        ? URL(fileURLWithPath: raw)
                        : current.appendingPathComponent(raw).standardizedFileURL
                    let commonFile = gitDir.appendingPathComponent("commondir")
                    if let rel = try? String(contentsOf: commonFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines), !rel.isEmpty {
                        let common = rel.hasPrefix("/")
                            ? URL(fileURLWithPath: rel)
                            : gitDir.appendingPathComponent(rel).standardizedFileURL
                        return common.appendingPathComponent("kumo", isDirectory: true)
                    }
                    return gitDir.appendingPathComponent("kumo", isDirectory: true)
                }
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// 4-byte SQLite header FileChangeCounter + WAL size/mtime fast fingerprint (0 SQLite locks!).
    static func fastDBFingerprint(at kumoDir: URL) -> String? {
        let db = kumoDir.appendingPathComponent("brain.db")
        guard let handle = try? FileHandle(forReadingFrom: db) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 28), header.count >= 28 else { return nil }
        let counter = header[24..<28].withUnsafeBytes { ptr in
            ptr.loadUnaligned(as: UInt32.self).bigEndian
        }
        let wal = kumoDir.appendingPathComponent("brain.db-wal")
        let attrs = try? FileManager.default.attributesOfItem(atPath: wal.path)
        let walSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let walMod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(counter):\(walSize):\(Int64(walMod * 1000))"
    }

    /// Reads active claims & dead ends directly via bundled `libsqlite3` (sub-millisecond, read-only)
    /// so `withTeamBoard` and Inspector Brain stay instant even without spawning a subprocess.
    static func readBrainSummaryDirect(for folder: String) -> (claims: [KumoClaim], deadEnds: [KumoDeadEnd], agents: [KumoAgentRecord]) {
        guard let dir = kumoDirectory(for: folder) else { return ([], [], []) }
        let dbPath = dir.appendingPathComponent("brain.db").path
        guard FileManager.default.fileExists(atPath: dbPath) else { return ([], [], []) }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else { return ([], [], []) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)

        var claims: [KumoClaim] = []
        let claimSQL = """
            SELECT id, subject_key, content, status, confidence, author_agent, version, updated_at
            FROM claims
            WHERE superseded_by IS NULL AND status != 'invalidated'
            ORDER BY updated_at DESC LIMIT 20
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, claimSQL, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                claims.append(KumoClaim(
                    id: colText(stmt, 0),
                    subjectKey: colText(stmt, 1),
                    content: colText(stmt, 2),
                    status: colText(stmt, 3),
                    confidence: sqlite3_column_double(stmt, 4),
                    authorAgent: colText(stmt, 5),
                    version: Int(sqlite3_column_int(stmt, 6)),
                    updatedAt: colText(stmt, 7)))
            }
        }
        sqlite3_finalize(stmt)

        var deadEnds: [KumoDeadEnd] = []
        let deadSQL = """
            SELECT id, lane_id, hypothesis, failure_mode, author_agent
            FROM dead_ends
            ORDER BY created_at DESC LIMIT 12
            """
        stmt = nil
        if sqlite3_prepare_v2(db, deadSQL, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                deadEnds.append(KumoDeadEnd(
                    id: colText(stmt, 0),
                    laneId: colText(stmt, 1),
                    hypothesis: colText(stmt, 2),
                    failureMode: colText(stmt, 3),
                    authorAgent: colText(stmt, 4)))
            }
        }
        sqlite3_finalize(stmt)

        var agents: [KumoAgentRecord] = []
        let agentSQL = """
            SELECT agent_path, engine, model, role, state, cache_read_tokens, input_tokens
            FROM agents
            ORDER BY last_seen DESC LIMIT 16
            """
        stmt = nil
        if sqlite3_prepare_v2(db, agentSQL, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                agents.append(KumoAgentRecord(
                    agentPath: colText(stmt, 0),
                    engine: colText(stmt, 1),
                    model: colText(stmt, 2),
                    role: colText(stmt, 3),
                    state: colText(stmt, 4),
                    cacheReadTokens: sqlite3_column_int64(stmt, 5),
                    inputTokens: sqlite3_column_int64(stmt, 6)))
            }
        }
        sqlite3_finalize(stmt)

        return (claims, deadEnds, agents)
    }

    /// Compact <=450-char Kumo Brain brief section appended to new Tako agent tasks when the
    /// repo's shared Brain has active claims or ruled-out dead ends.
    static func briefSection(for folder: String, limit: Int = 450) -> String? {
        let (claims, deadEnds, _) = readBrainSummaryDirect(for: folder)
        guard !claims.isEmpty || !deadEnds.isEmpty else { return nil }
        var lines = ["Kumo shared Brain (active claims & ruled-out dead ends):"]
        for c in claims.prefix(4) {
            let key = c.subjectKey.isEmpty ? c.id : c.subjectKey
            lines.append("- [\(key)] \(clip(c.content, 95))")
        }
        for d in deadEnds.prefix(3) {
            lines.append("- [DEAD END] \(clip(d.hypothesis, 70)) (failed: \(clip(d.failureMode, 50)))")
        }
        let joined = lines.joined(separator: "\n")
        return clip(joined, limit)
    }

    /// Fire-and-forget mirror of a Tako `team_board` note into Kumo's shared SQLite Brain so
    /// Kumo swarms and Tako panes always share one unified state.
    static func mirrorBoardNote(folder: String, author: String, text: String) {
        guard let bin = KumoAdapter.binaryPath(), let dir = kumoDirectory(for: folder) else { return }
        DispatchQueue.global(qos: .utility).async {
            let subject = "board.\(author)"
            _ = runProcess(bin, [
                "--kumo-dir", dir.path,
                "commit",
                "--kind", "claim",
                "--subject", subject,
                "--agent", "/root/\(author)",
                text,
            ], timeout: 8)
        }
    }

    /// Run `kumo status --json` off the main thread to fetch live 4-pool quotas + Brain state.
    static func fetchFullStatus(for folder: String) -> KumoStatusResponse? {
        guard let bin = KumoAdapter.binaryPath() else { return nil }
        var args: [String] = []
        if let dir = kumoDirectory(for: folder) {
            args += ["--kumo-dir", dir.path]
        }
        args += ["status", "--json"]
        guard let out = runProcess(bin, args, timeout: 15),
              let data = out.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KumoStatusResponse.self, from: data)
    }

    private static func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let clean = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return clean.count <= limit ? clean : String(clean.prefix(limit - 1)) + "…"
    }
}
