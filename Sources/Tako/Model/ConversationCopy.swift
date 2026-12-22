import Foundation

/// Takes one conversation, with everything it keeps on disk, from one account's config root to
/// another's. Each file is written beside its place and renamed into it, the transcript last, so a
/// copy that fails partway leaves the other account as it was. A copy there that this one doesn't
/// contain is never lost: a newer one stops the move, an older one is kept aside.
enum ConversationCopy {
    enum Failure: Error, Equatable {
        case notFound
        /// The other account went further with this conversation than the one being moved.
        case newerThere
        case io(String)

        var explanation: String {
            switch self {
            case .notFound: return "Its saved conversation wasn't found on this Mac."
            case .newerThere: return "That account already has a newer copy of this conversation, which the move would replace."
            case .io(let message): return "Its conversation couldn't be copied: \(message)"
            }
        }
    }

    /// `file` relative to `root`; nil when it isn't inside.
    static func path(of file: URL, under root: URL) -> String? {
        // A walk of the folder yields resolved paths (/private/var, a linked ~/.claude).
        for (file, root) in [(file.path, root.path), (file.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path)]
        where file.hasPrefix(root + "/") { return String(file.dropFirst(root.count + 1)) }
        return nil
    }

    /// Copies `items` (paths under `source`, the transcript last).
    static func copy(_ items: [String], from source: URL, to destination: URL) -> Result<Void, Failure> {
        guard let transcript = items.last else { return .failure(.notFound) }
        let from = source.appendingPathComponent(transcript), to = destination.appendingPathComponent(transcript)
        if isAhead(to, of: from) { return .failure(.newerThere) }
        do {
            for item in items.dropLast() {
                try merge(source.appendingPathComponent(item), into: destination.appendingPathComponent(item))
            }
            try place(from, at: to)
            return .success(())
        } catch {
            return .failure(.io(error.localizedDescription))
        }
    }

    /// Copies project memory files the destination has none of. One it has, even an older one, is
    /// that account's own.
    static func copyMissing(_ item: String, from source: URL, to destination: URL) throws {
        try merge(source.appendingPathComponent(item), into: destination.appendingPathComponent(item), replacing: false)
    }

    /// Whether `other` holds something `file` doesn't and was written later.
    private static func isAhead(_ other: URL, of file: URL) -> Bool {
        guard let there = modified(other), let here = modified(file), there > here else { return false }
        return !isPrefix(other, of: file)
    }

    /// A folder's files, one by one; files only the destination has stay.
    private static func merge(_ source: URL, into destination: URL, replacing: Bool = true) throws {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isFolder) else { return }
        guard isFolder.boolValue else {
            if replacing || !fm.fileExists(atPath: destination.path) { try place(source, at: destination) }
            return
        }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            try merge(source.appendingPathComponent(name), into: destination.appendingPathComponent(name), replacing: replacing)
        }
    }

    /// Puts a copy of `file` at `target`: temporary name first, then one rename.
    private static func place(_ file: URL, at target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = target.appendingPathExtension("tako-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: temporary) }
        try fm.copyItem(at: file, to: temporary)
        if fm.fileExists(atPath: target.path), !isPrefix(target, of: file) {
            // Not a .jsonl any more, so the CLI doesn't take it for a second conversation.
            let aside = target.appendingPathExtension("replaced-\(Int(Date().timeIntervalSince1970))")
            if !fm.fileExists(atPath: aside.path) { try fm.copyItem(at: target, to: aside) }
        }
        guard rename(temporary.path, target.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
    }

    private static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// Whether `file` begins with everything in `prefix`: a transcript only ever grows, so an
    /// earlier copy of the same conversation is the start of the later one.
    static func isPrefix(_ prefix: URL, of file: URL) -> Bool {
        guard let left = try? FileHandle(forReadingFrom: prefix), let right = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? left.close(); try? right.close() }
        do {
            while let part = try left.read(upToCount: 1 << 20), !part.isEmpty {
                guard try right.read(upToCount: part.count) == part else { return false }
            }
            return true
        } catch {
            return false
        }
    }
}

/// What a moved conversation may take along besides itself. Both can hold one account's private
/// data (a client's notes, a server's key), so each account has its own choice, off until the user
/// turns it on.
enum AccountSharing: String, CaseIterable {
    case memory, mcpServers

    /// Tests swap in their own suite.
    nonisolated(unsafe) static var defaults = UserDefaults.standard

    private func key(_ account: AgentAccount) -> String { "accountTakes.\(rawValue).\(account.key)" }

    static func isOn(_ item: AccountSharing, for account: AgentAccount) -> Bool { defaults.bool(forKey: item.key(account)) }
    static func set(_ on: Bool, _ item: AccountSharing, for account: AgentAccount) { defaults.set(on, forKey: item.key(account)) }
}
