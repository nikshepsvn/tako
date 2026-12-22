import Compression
import Foundation

/// What an agent's folder will take here, found out by this Mac before any of it is written out. What the
/// box said of it isn't proven, and a parcel of a few KB can hold a file of any size.
enum MoveMeasure {
    static func check(_ commit: String, patches: [URL], root: String, _ limits: MoveLimits) throws {
        let changes = try patches.reduce(0) { try $0 + MovePatch.size($1, limit: limits.unpacked) }
        let most = limits.left(root)
        guard let files = try files(of: commit, at: root, most: most) else { throw limits.tooFull(root, for: "the agent's folder") }
        try limits.check(files: files + changes, root: root)
    }

    /// Bytes the files of a commit take on the disk; nil when that is more than `most`. It stops there: ten
    /// small objects can stand for a folder of a billion files.
    static func files(of commit: String, at root: String, most: Int) throws -> Int? {
        let script = #"""
        { "$1" -C "$2" ls-tree -r -l "$3"; echo "end $?"; } | LC_ALL=C awk -v most="$4" '
          $1 == "end" { ended = ($2 == 0); next }
          { sum += $4 + 4096; if (sum > most) { over = 1; exit } }
          END { if (over) print "over"; else if (ended) printf "%.0f\n", sum }'
        """#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", Git.executable, root, commit, String(max(0, most))]
        let said = try ChildProcess.run(process, capturesErrors: true, timeout: 300)
        let answer = String(decoding: said.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if answer == "over" { return nil }
        guard let bytes = Int(answer) else { throw MoveFailure("git couldn't read commit \(commit.prefix(8))") }
        return bytes
    }
}

/// The size of what a patch makes, read from the patch. Strict: git would take a number in more ways than
/// one, and what Tako can't read for sure it doesn't let git apply.
enum MovePatch {
    /// The bytes it can add to a folder. Throws when its binary files are over `limit`, as they are or as
    /// they were: git keeps both in memory.
    static func size(_ file: URL, limit: Int) throws -> Int {
        let patch = try Data(contentsOf: file, options: .mappedIfSafe)
        return try patch.withUnsafeBytes { bytes in
            var lines = Lines(bytes), files = 0, isNew = true
            var (made, before) = (0, 0)
            while let line = lines.next() {
                // The lines of a text file all begin with a space, a plus, a minus or a backslash.
                guard let first = line.first, "dGlcr".utf8.contains(first) else { continue }
                let text = String(decoding: line.prefix(64), as: UTF8.self)
                if text.hasPrefix("diff --git ") { (files, isNew) = (files + 1, true) }
                if text.hasPrefix("GIT binary patch") { isNew = true }
                // Tako's own patches have none, and each would be a file for a hundred bytes.
                if text.hasPrefix("copy ") || text.hasPrefix("rename ") { throw unreadable }
                guard let bytes = try binary(text, &lines) else { continue }
                if isNew { made += bytes } else { before += bytes }
                isNew = false
                guard bytes <= limit, made <= limit, before <= limit else {
                    throw MoveFailure("the agent's uncommitted changes are too large: Tako brings \(MoveLimits.size(limit)) home at most. Push the work, or delete large files that git doesn't need")
                }
            }
            return patch.count + files * 4096 + made
        }
    }

    private static let unreadable = MoveFailure("Tako couldn't tell how large the agent's uncommitted changes are")

    /// The size of the file that a "literal" or "delta" line begins; nil for any other line.
    private static func binary(_ line: String, _ lines: inout Lines) throws -> Int? {
        guard let kind = ["literal ", "delta "].first(where: line.hasPrefix) else { return nil }
        let digits = line.dropFirst(kind.count)
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int(digits), size < 1 << 40 else { throw unreadable }
        return kind == "literal " ? size : try size + delta(lines)
    }

    /// What a delta makes: it says so in its second number, after the size of what it starts from.
    private static func delta(_ after: Lines) throws -> Int {
        var lines = after, packed: [UInt8] = []
        // The first bytes are enough, and they come with the tables they are packed by.
        for _ in 0..<40 {
            guard let line = lines.next(), !line.isEmpty else { break }
            packed += try base85(line)
        }
        var start = [UInt8](repeating: 0, count: 20)
        // Without zlib's own two bytes, which this doesn't know.
        let count = packed.dropFirst(2).withContiguousStorageIfAvailable { compression_decode_buffer(&start, start.count, $0.baseAddress!, $0.count, nil, COMPRESSION_ZLIB) } ?? 0
        var bytes = start.prefix(count)[...]
        guard packed.count > 2, number(&bytes) != nil, let size = number(&bytes) else { throw unreadable }
        return size
    }

    /// Seven bits a byte, the lowest first.
    private static func number(_ bytes: inout ArraySlice<UInt8>) -> Int? {
        var value = 0
        for shift in stride(from: 0, to: 42, by: 7) {
            guard let byte = bytes.popFirst() else { return nil }
            value |= Int(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
        }
        return nil
    }

    private static let digits: [UInt8: UInt32] = Dictionary(uniqueKeysWithValues:
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~".utf8.enumerated().map { ($1, UInt32($0)) })

    /// One line of git's base 85: how many bytes it holds, then five digits for each four.
    private static func base85(_ line: Slice<UnsafeRawBufferPointer>) throws -> [UInt8] {
        guard let first = line.first else { throw unreadable }
        let count = (65...90).contains(first) ? Int(first) - 64 : (97...122).contains(first) ? Int(first) - 70 : 0
        let text = Array(line.dropFirst())
        guard count > 0, text.count == (count + 3) / 4 * 5 else { throw unreadable }
        var bytes: [UInt8] = []
        for start in stride(from: 0, to: text.count, by: 5) {
            let word = try text[start..<start + 5].reduce(UInt32(0)) { sum, letter in
                guard let digit = digits[letter] else { throw unreadable }
                return sum &* 85 &+ digit
            }
            bytes += [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: word >> $0) }
        }
        return Array(bytes.prefix(count))
    }

    private struct Lines {
        private let bytes: UnsafeRawBufferPointer
        private var at = 0
        init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

        mutating func next() -> Slice<UnsafeRawBufferPointer>? {
            guard at < bytes.count, let base = bytes.baseAddress else { return nil }
            let start = at, end = memchr(base + start, 10, bytes.count - start).map { UnsafeRawPointer($0) - base } ?? bytes.count
            at = end + 1
            return bytes[start..<end]
        }
    }
}
