import Darwin
import Foundation
import SQLite3

/// Codex and Antigravity resume by ID from a single file. Keep the old file
/// beside it, outside the CLI's filename pattern, until and after the switch.
struct MoveHistoryLanding: Sendable {
    /// No paths come from the record. Reconstruct them from the local session
    /// and a checked rollout name. File numbers distinguish replacements.
    private struct Receipt: Codable, Equatable, Sendable {
        let nonce: UUID
        let id: String
        let rollout: String?
        let previous: UInt64?
        let incoming: UInt64
        let talk: String
    }

    private let receipt: Receipt
    private let marker: URL
    private let target: URL
    private var backup: URL { target.appendingPathExtension("replaced-\(receipt.nonce)") }
    private var failed: URL { target.appendingPathExtension("failed-\(receipt.nonce)") }
    private static let conflict = MoveFailure("the saved conversation on this Mac changed or is in use. Its files have been kept")
    private static let invalid = MoveFailure("the box didn't send a valid saved conversation for this agent")

    private static func marker(_ spec: LaunchSpec, root: URL) -> URL {
        root.appendingPathComponent(".tako-return-\(spec.id.uuidString).json")
    }

    private static func path(_ spec: LaunchSpec, id: String, rollout: String?) throws -> String {
        guard UUID(uuidString: id) != nil, spec.agentSessionId == id else { throw invalid }
        if spec.kind == .agy { return "antigravity-cli/conversations/\(id).db" }
        guard spec.kind == .codex, let name = rollout, CloudTransport.isSafePathPart(name),
              name.range(of: "^rollout-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-\(id)[.]jsonl$", options: .regularExpression) != nil else { throw invalid }
        let day = name.dropFirst("rollout-".count).prefix(10).replacingOccurrences(of: "-", with: "/")
        return "sessions/\(day)/\(name)"
    }

    private static func destination(_ path: String, root: URL) throws -> URL {
        let fm = FileManager.default
        var parent = root.resolvingSymlinksInPath()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for part in path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(part))
            if !fm.fileExists(atPath: parent.path) {
                try fm.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            guard try fm.attributesOfItem(atPath: parent.path)[.type] as? FileAttributeType == .typeDirectory else { throw conflict }
        }
        return parent.appendingPathComponent((path as NSString).lastPathComponent)
    }

    private static func number(_ url: URL) throws -> UInt64? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw conflict
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw conflict }
        return UInt64(info.st_ino)
    }

    private static func move(_ file: URL, to destination: URL) throws {
        guard renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw conflict }
    }

    private static func checkDatabase(_ url: URL) throws {
        // Validate the standalone archive file without reading any sidecars
        // that might have come in the same parcel.
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(url.absoluteString + "?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA trusted_schema=OFF", nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "PRAGMA quick_check(1)", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let result = sqlite3_column_text(statement, 0),
              String(cString: result) == "ok", sqlite3_step(statement) == SQLITE_DONE else { throw invalid }
        sqlite3_finalize(statement)
        statement = nil
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_schema WHERE type='table' LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw invalid }
    }

    private static func checkClosed(_ file: URL) throws {
        for suffix in ["-wal", "-shm", "-journal"] {
            guard try number(URL(fileURLWithPath: file.path + suffix)) == nil else { throw conflict }
        }
    }

    /// A read-only snapshot can leave a WAL and shared memory file behind.
    /// Only SQLite may checkpoint or remove them. If another client still
    /// holds the WAL open, leave the conversation in place and retry later.
    private static func closeWAL(_ file: URL, expected: String? = nil) throws {
        guard file.pathExtension == "db" else { return }
        guard try number(URL(fileURLWithPath: file.path + "-journal")) == nil else { throw conflict }
        let wal = try number(URL(fileURLWithPath: file.path + "-wal"))
        let shm = try number(URL(fileURLWithPath: file.path + "-shm"))
        guard wal != nil || shm != nil else { return }
        if let expected {
            guard try CarryParcel.hex(MoveConversation.snapshot(file)) == expected else { throw conflict }
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw conflict
        }
        let read = sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA schema_version", nil, nil, nil)
        // macOS SQLite can keep WAL files even after the last close. Opt out on
        // this connection so SQLite itself can clean up if it holds the final lock.
        var persist: Int32 = 0
        let configured = sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
        guard sqlite3_close(db) == SQLITE_OK, read == SQLITE_OK, configured == SQLITE_OK else { throw conflict }
        try checkClosed(file)
    }

    private static func fingerprint(_ url: URL, database: Bool) throws -> String {
        if database {
            try checkClosed(url)
            let bytes = try MoveConversation.snapshot(url, immutable: true)
            try checkClosed(url)
            return CarryParcel.hex(bytes)
        }
        return CarryParcel.hex(try Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func place(_ scratch: URL, spec: LaunchSpec, history: MoveHistory, talk: String,
                      original: String?, rollout: String?) throws -> MoveHistoryLanding {
        guard let id = spec.agentSessionId else { throw invalid }
        let path = try path(spec, id: id, rollout: rollout)
        let source = try destination(spec.kind == .agy ? "conversation.db" : "talk/\(id).jsonl", root: scratch)
        guard try number(source) != nil else { throw invalid }
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard !data.isEmpty, CarryParcel.hex(data) == talk else { throw invalid }
        if spec.kind == .agy {
            try checkDatabase(source)
        } else {
            let line = data.prefix(while: { $0 != 10 })
            guard let meta = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  meta["type"] as? String == "session_meta",
                  (meta["payload"] as? [String: Any])?["id"] as? String == id else { throw invalid }
        }

        let target = try destination(path, root: history.root)
        if let known = history.items.last, known != path { throw conflict }
        let previous = try number(target)
        if previous != nil {
            guard let original, history.items.last == path else { throw conflict }
            try closeWAL(target, expected: original)
            guard try fingerprint(target, database: spec.kind == .agy) == original else { throw conflict }
        }
        let marker = marker(spec, root: history.root)
        let nonce = UUID()
        let staged = target.appendingPathExtension("incoming-\(nonce)")
        let fd = open(staged.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw conflict }
        defer { try? FileManager.default.removeItem(at: staged) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try output.write(contentsOf: data)
        try output.close()
        guard let incoming = try number(staged) else { throw conflict }
        let receipt = Receipt(nonce: nonce, id: id, rollout: rollout, previous: previous, incoming: incoming, talk: talk)
        let landing = MoveHistoryLanding(receipt: receipt, marker: marker, target: target)
        try JSONEncoder().encode(receipt).write(to: marker, options: .withoutOverwriting)
        do {
            if let previous {
                guard try number(target) == previous else { throw conflict }
                try move(target, to: landing.backup)
                guard try number(landing.backup) == previous else { throw conflict }
                guard try fingerprint(landing.backup, database: spec.kind == .agy) == original else { throw conflict }
            }
            try checkClosed(target)
            try move(staged, to: target)
            return landing
        } catch {
            try landing.rollback()
            throw error
        }
    }

    func commit() throws {
        guard try Self.number(marker) != nil else { return }
        guard try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: marker)) == receipt else { throw Self.conflict }
        try FileManager.default.removeItem(at: marker)
    }

    /// Restore only our own files. A resumed CLI may already have written more
    /// to its copy, so preserve it outside the resume path as well.
    func rollback() throws {
        let current = try Self.number(target)
        if current == receipt.incoming {
            try Self.closeWAL(target)
            try Self.checkClosed(target)
            try Self.move(target, to: failed)
        } else if current != nil, current != receipt.previous {
            throw Self.conflict
        }
        if let previous = receipt.previous, current != previous {
            guard try Self.number(backup) == previous else { throw Self.conflict }
            try Self.checkClosed(target)
            try Self.move(backup, to: target)
        }
        try commit()
    }

    static func recover(_ record: MoveRecord, root: URL) throws {
        guard record.direction == .toMac, let spec = record.new, spec.kind == .agy || spec.kind == .codex else { return }
        let marker = marker(spec, root: root)
        guard try number(marker) != nil else { return }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: marker))
        guard receipt.talk == record.copied?.talk, record.session == spec.id else { throw conflict }
        let path = try path(spec, id: receipt.id, rollout: receipt.rollout)
        let landing = MoveHistoryLanding(receipt: receipt, marker: marker, target: try destination(path, root: root))
        if record.hasSwitched { try landing.commit() } else { try landing.rollback() }
    }
}
