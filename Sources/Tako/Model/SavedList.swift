import Foundation

/// A list Tako keeps on disk as a JSON array, read entry by entry. Decoded as one value, a single
/// entry this build doesn't know (written by a newer Tako before a rollback) emptied the whole
/// list, and the next save made that permanent.
struct SavedList<Entry> {
    var entries: [Entry] = []
    /// Entries that are valid JSON but not readable as `Entry`, byte for byte as they were, so a
    /// save writes them back for the build that can read them.
    var unreadable: [Data] = []
    /// Pieces that aren't JSON at all (a file cut short). Only the backup still has them.
    var damaged = 0

    /// How many entries this build couldn't use.
    var missing: Int { unreadable.count + damaged }
}

enum SavedListFile {
    static func read<Entry: Decodable>(_ data: Data, as type: Entry.Type) -> SavedList<Entry> {
        var list = SavedList<Entry>()
        guard !data.isEmpty else { return list }
        guard let (elements, complete) = elements(of: data) else {
            list.damaged = 1
            return list
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for element in elements {
            if let entry = try? decoder.decode(Entry.self, from: element) {
                list.entries.append(entry)
            } else if (try? JSONSerialization.jsonObject(with: element, options: .fragmentsAllowed)) != nil {
                list.unreadable.append(element)
            } else {
                list.damaged += 1
            }
        }
        // Cut off between two entries, there is no broken piece to count, but something is gone.
        if !complete, list.damaged == 0 { list.damaged = 1 }
        return list
    }

    static func read<Entry: Decodable>(_ url: URL, as type: Entry.Type) -> SavedList<Entry> {
        do {
            return read(try Data(contentsOf: url), as: type)
        } catch {
            // No file is an empty list. One that is there but can't be read is a list not seen.
            let exists = FileManager.default.fileExists(atPath: url.path)
            return SavedList(damaged: exists ? 1 : 0)
        }
    }

    /// The array's text: `entries` encoded as before, then what couldn't be read, unchanged.
    static func encode<Entry: Encodable>(_ entries: [Entry], unreadable: [Data], pretty: Bool) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if pretty { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
        guard !unreadable.isEmpty else { return try encoder.encode(entries) }
        let parts = try entries.map { try encoder.encode($0) } + unreadable
        return Data("[\n".utf8) + Data(parts.joined(separator: Data(",\n".utf8))) + Data("\n]".utf8)
    }

    /// Saves `entries` over the list at `url`, keeping whatever in the file can't be read. For
    /// lists loaded and saved in one go, which have nowhere to hold those entries meanwhile.
    static func rewrite<Entry: Codable>(_ entries: [Entry], at url: URL, pretty: Bool = false) throws {
        let kept = read(url, as: Entry.self).unreadable
        try encode(entries, unreadable: kept, pretty: pretty).write(to: url, options: .atomic)
    }

    /// The text of each element of a JSON array, and whether the array was closed. Nil when
    /// `data` isn't an array. Finds the elements by their brackets and quotes alone, so one that
    /// is broken inside doesn't hide the others.
    static func elements(of data: Data) -> (elements: [Data], complete: Bool)? {
        let bytes = [UInt8](data)
        let space: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        let (quote, escape, comma) = (UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: ","))
        guard var index = bytes.firstIndex(where: { !space.contains($0) }), bytes[index] == UInt8(ascii: "[") else { return nil }
        index += 1
        var found: [Data] = []
        var start = index, depth = 0, inString = false
        func close(at end: Int) {
            var (first, last) = (start, end)
            while first < last, space.contains(bytes[first]) { first += 1 }
            while last > first, space.contains(bytes[last - 1]) { last -= 1 }
            if first < last { found.append(Data(bytes[first..<last])) }
        }
        while index < bytes.count {
            let byte = bytes[index]
            if inString {
                if byte == escape { index += 1 } else if byte == quote { inString = false }
            } else if byte == quote {
                inString = true
            } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                depth += 1
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                if depth == 0 { close(at: index); return (found, true) }
                depth -= 1
            } else if byte == comma, depth == 0 {
                close(at: index)
                start = index + 1
            }
            index += 1
        }
        close(at: bytes.count)
        return (found, false)
    }

    // MARK: - Backups

    /// How many dated copies of each list are kept.
    static let backupsKept = 5

    /// Copies the list at `url` into `backups/` beside it, named for the moment, and drops the
    /// oldest copies over `keep`. Copies of a list with entries that couldn't be read are kept
    /// apart (`tag`), so a week of ordinary launches never pushes the one that matters out.
    /// Nothing is copied when the newest copy is the same. Returns the copy; nil without a list.
    @discardableResult
    static func backUp(_ url: URL, tag: String = "", keep: Int = backupsKept, now: Date = Date()) throws -> URL? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let folder = url.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let prefix = url.deletingPathExtension().lastPathComponent + (tag.isEmpty ? "" : "-" + tag) + "-"
        let earlier = backups(in: folder, prefix: prefix)
        if let newest = earlier.last, (try? Data(contentsOf: newest)) == data { return newest }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd-HHmmss"
        let copy = folder.appendingPathComponent(prefix + format.string(from: now) + ".json")
        try data.write(to: copy, options: .atomic)
        for old in backups(in: folder, prefix: prefix).dropLast(keep) { try? FileManager.default.removeItem(at: old) }
        return copy
    }

    /// Oldest first: the date in the name sorts as text. A name with another tag has a letter
    /// where the date's first digit goes.
    private static func backups(in folder: URL, prefix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.dropFirst(prefix.count).first?.isNumber == true }.sorted()
            .map { folder.appendingPathComponent($0) }
    }
}
