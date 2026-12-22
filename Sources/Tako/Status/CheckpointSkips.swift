import Foundation

/// Large files Git doesn't track (renders, models, archives) are left out of checkpoints: every
/// version of one would be stored in the user's repository for good. Each checkpoint records what
/// it left out, so a revert knows which files it has no copy of and never touches those.
extension Checkpoints {
    /// In one repository of 10 GB of checkpoints, files over 5 MB were 90% of the bytes and nearly
    /// all video; source, lockfiles and screenshots stay well under it. Files Git tracks are
    /// kept whatever their size: the repository already stores them.
    static let largeFile: Int64 = 5 << 20

    /// A file a checkpoint has no copy of, and what it looked like, to tell later if it changed.
    struct Skipped: Codable, Equatable {
        /// From the repository root.
        let path: String
        let bytes: Int64
        /// Nanoseconds since the epoch.
        let modified: Int64
    }

    /// A checkpoint and what it left out.
    struct Snapshot {
        let commit: String
        let root: String
        let skipped: [Skipped]
    }

    /// A file a revert left as it is, and why.
    struct LeftFile: Equatable {
        enum Reason: Equatable {
            /// Too large for a checkpoint: changed, deleted or made since.
            case changed, deleted, created
            /// Something no checkpoint holds (an ignored file, say) is where the file was.
            case unsaved
            /// A folder with its own Git repository: a checkpoint holds only its commit's id.
            case repository
        }

        let path: String
        let reason: Reason
    }

    /// A finished restore.
    struct Restored: Equatable {
        /// The workspace from just before, to undo the restore with.
        let undo: String
        /// What it couldn't put back.
        var left: [LeftFile] = []
    }

    /// Names every file a revert left alone, up to `limit`; nil when it put everything back.
    static func describe(_ left: [LeftFile], limit: Int = 50) -> String? {
        guard !left.isEmpty else { return nil }
        let names = left.prefix(limit).map { file -> String in
            switch file.reason {
            case .changed: return "\(file.path) (changed)"
            case .deleted: return "\(file.path) (deleted, no copy saved)"
            case .created: return "\(file.path) (new)"
            case .unsaved: return "\(file.path) (no saved copy of what's there now)"
            case .repository: return "\(file.path) (its own Git repository)"
            }
        }
        let more = left.count > limit ? " and \(left.count - limit) more" : ""
        var text = "Not reverted: " + names.joined(separator: ", ") + more + "."
        if left.contains(where: { [.changed, .deleted, .created].contains($0.reason) }) {
            text += " Checkpoints don't save files over \(largeFile >> 20) MB that Git doesn't track."
        }
        return text
    }

    // MARK: - What a checkpoint leaves out

    /// Untracked, not ignored files over `largeFile`, by the index in `environment`. Nil when Git
    /// can't list them.
    static func largeUntracked(at path: String, root: String, environment: [String: String], excluding: [String]) -> [Skipped]? {
        let arguments = ["ls-files", "--others", "--exclude-standard", "-z", "--full-name", "--", ":/"] + excluding
        guard let listing = Git.run(arguments, at: path, environment: environment, trim: false) else { return nil }
        return listing.split(separator: "\0").compactMap { name in
            skippedFile(String(name), root: root).flatMap { $0.bytes > largeFile ? $0 : nil }
        }
    }

    /// The regular file at `path` as it is now; nil when there is none.
    static func skippedFile(_ path: String, root: String) -> Skipped? {
        guard let info = fileInfo((root as NSString).appendingPathComponent(path)), info.st_mode & S_IFMT == S_IFREG else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        return Skipped(path: path, bytes: Int64(info.st_size), modified: Int64(modified.tv_sec) * 1_000_000_000 + Int64(modified.tv_nsec))
    }

    /// `lstat`: a link is itself, not what it points to.
    static func fileInfo(_ full: String) -> stat? {
        var info = stat()
        return lstat(full, &info) == 0 ? info : nil
    }

    static func isFolder(_ full: String) -> Bool { fileInfo(full).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }

    private static let marker = "Tako-Skipped: "

    /// The checkpoint's message: its prompt, then one line per file left out.
    static func message(_ text: String, skipped: [Skipped]) -> String {
        guard !skipped.isEmpty else { return text }
        let encoder = JSONEncoder()
        let lines = skipped.compactMap { try? encoder.encode($0) }.map { marker + String(decoding: $0, as: UTF8.self) }
        return text + "\n\n" + lines.joined(separator: "\n") + "\n"
    }

    /// What `commit` left out. Nil when it can't be read, which must never pass for "nothing".
    static func skipped(in commit: String, at path: String, environment: [String: String] = [:]) -> [Skipped]? {
        guard let text = Git.run(["cat-file", "commit", commit], at: path, environment: environment, trim: false) else { return nil }
        var found: [Skipped] = []
        for line in text.split(separator: "\n") where line.hasPrefix(marker) {
            guard let file = try? JSONDecoder().decode(Skipped.self, from: Data(line.dropFirst(marker.count).utf8)) else { return nil }
            found.append(file)
        }
        return found
    }

    /// The same file to a Mac's disk, which ignores case ("Clip.mp4" is "clip.mp4").
    static func diskName(_ path: String) -> String { path.lowercased() }

    // MARK: - Comparing

    /// What differs between two checkpoints: the files Git compares, and the large ones only
    /// their recorded size and date tell apart.
    struct Changes {
        var files: [String]
        /// Left out of at least one side, so there is nothing to show or compare.
        var large: [String]
        /// Left out of at least one side, changed or not: Git would call these added or deleted.
        var unsaved: [String]
    }

    static func changes(at path: String, from: String, to: String, environment: [String: String] = [:]) -> Changes {
        let raw = paths(at: path, from: from, to: to, filter: nil, environment: environment)
        // Unreadable only costs a name in a list here; `restore` refuses to go on without them.
        let before = skipped(in: from, at: path, environment: environment) ?? []
        let after = skipped(in: to, at: path, environment: environment) ?? []
        guard !before.isEmpty || !after.isEmpty else { return Changes(files: raw, large: [], unsaved: []) }
        let old = Dictionary(before.map { (diskName($0.path), $0) }, uniquingKeysWith: { first, _ in first })
        let new = Dictionary(after.map { (diskName($0.path), $0) }, uniquingKeysWith: { first, _ in first })
        let either = old.merging(new) { _, latest in latest }
        let large = either.filter { old[$0.key] != new[$0.key] }.map(\.value.path).sorted()
        return Changes(files: raw.filter { either[diskName($0)] == nil }, large: large, unsaved: either.map(\.value.path).sorted())
    }

    /// Large files in a turn's diff, in Git's own format, so the change isn't hidden.
    static func largePatch(_ files: [String]) -> String {
        files.filter { !$0.contains("\n") }.map {
            "diff --git a/\($0) b/\($0)\n Changed. It's over \(largeFile >> 20) MB and Git doesn't track it, so Tako keeps no copy to show or revert to.\n"
        }.joined()
    }

    /// Files both folders have with different contents, at least one too large for its snapshot:
    /// a merge of the snapshots can't see these conflicts.
    static func largeConflicts(_ a: Snapshot, _ b: Snapshot) -> [String] {
        Set((a.skipped + b.skipped).map(\.path)).filter { path in
            guard let left = skippedFile(path, root: a.root), let right = skippedFile(path, root: b.root), left != right else { return false }
            return left.bytes != right.bytes
                || !FileManager.default.contentsEqual(atPath: (a.root as NSString).appendingPathComponent(path),
                                                      andPath: (b.root as NSString).appendingPathComponent(path))
        }.sorted()
    }

    // MARK: - Restoring around them

    /// Large files in `scope` that aren't as the checkpoint saw them. `now` is what the workspace
    /// holds that is too large to save; `handled` are named elsewhere.
    static func leftLarge(then: [Skipped], now: [Skipped], root: String, handled: Set<String>, scope: Set<String>?) -> [LeftFile] {
        func wanted(_ path: String) -> Bool { !handled.contains(path) && scope?.contains(path) ?? true }
        let known = Set(then.map { diskName($0.path) })
        let old = then.filter { wanted($0.path) }.compactMap { file -> LeftFile? in
            guard fileInfo((root as NSString).appendingPathComponent(file.path)) != nil else { return LeftFile(path: file.path, reason: .deleted) }
            return skippedFile(file.path, root: root) == file ? nil : LeftFile(path: file.path, reason: .changed)
        }
        let new = now.filter { wanted($0.path) && !known.contains(diskName($0.path)) }.map { LeftFile(path: $0.path, reason: .created) }
        return old + new
    }

    /// Whether the file on disk already has the checkpoint's contents. Hashing writes nothing.
    static func matches(_ path: String, commit: String, root: String) -> Bool {
        guard let saved = Git.run(["rev-parse", "--verify", "-q", "\(commit):\(path)"], at: root) else { return false }
        return Git.run(["hash-object", "--path=" + path, "--", (root as NSString).appendingPathComponent(path)], at: root) == saved
    }

    /// Whether writing `path` would first remove something: a folder that isn't empty in its
    /// place, or a file where one of its parent folders goes.
    static func isBlocked(_ path: String, root: String) -> Bool {
        if isFolder((root as NSString).appendingPathComponent(path)) { return true }
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            let full = (root as NSString).appendingPathComponent(parent)
            if fileInfo(full) != nil, !isFolder(full) { return true }
            parent = (parent as NSString).deletingLastPathComponent
        }
        return false
    }
}
