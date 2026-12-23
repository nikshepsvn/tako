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

    /// Whether what an index holds fits on the disk as git will write it: `.gitattributes` can make a file
    /// many times larger on the way. `environment`: names that index. It has been measured by the above.
    static func checkWritten(at folder: String, _ environment: [String: String], root: String, _ limits: MoveLimits) throws {
        let why = "Tako couldn't tell how large the agent's folder is"
        func list(_ arguments: [String], input: Data? = nil) throws -> [String] {
            // An answer can be empty in the middle.
            try MoveGit.run(arguments, at: folder, environment: environment, input: input, or: why)
                .split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        }
        let tree = try MoveGit.line(["write-tree"], at: folder, environment: environment, or: why)
        // "100644 blob <id>    <size><tab><path>"; a submodule has no size.
        let sizes: [(path: String, size: Int)] = try list(["ls-tree", "-r", "-l", "-z", tree]).map { entry in
            let parts = entry.split(separator: "\t", maxSplits: 1), size = parts.first?.split(separator: " ").last
            guard parts.count == 2, let size, let bytes = size == "-" ? 0 : Int(size) else { throw MoveFailure(why) }
            return (String(parts[1]), bytes)
        }
        // This disk may take it for `.gitattributes`, which git then reads from there and not from the index.
        if let odd = sizes.first(where: { $0.path.split(separator: "/").contains(where: looksLikeAttributes) }) {
            throw MoveFailure("\(BoxText.printable(odd.path)) can't be told from .gitattributes on this Mac. Rename it first")
        }
        let grows = try growth(list(["check-attr", "--cached", "-z", "--stdin", "ident", "working-tree-encoding", "eol"], input: Data(sizes.map(\.path).joined(separator: "\0").utf8)),
                               marked: { try marked(at: folder, environment) })
        let endsLines = [("core.autocrlf", "true"), ("core.eol", "crlf")].contains { Git.run(["config", "--get", $0.0], at: folder, environment: environment)?.lowercased() == $0.1 }
        var sum = 0
        for (path, size) in sizes {
            let (bytes, isTooMuch) = size.multipliedReportingOverflow(by: grows[path, default: 1] * (endsLines ? 2 : 1))
            guard !isTooMuch, bytes < 1 << 50 else { throw limits.tooFull(root, for: "the agent's folder") }
            sum += bytes + 4096
        }
        try limits.check(files: sum, root: root)
    }

    /// How many times larger each file can get. `said`: path, attribute, value, and so on.
    private static func growth(_ said: [String], marked: () throws -> Set<String>) throws -> [String: Int] {
        guard said.count % 3 == 0 else { throw MoveFailure("git couldn't say what it does to the agent's files") }
        var grows: [String: Int] = [:], withIdent: [String] = []
        for at in stride(from: 0, to: said.count, by: 3) where !["unspecified", "unset", ""].contains(said[at + 2]) {
            switch said[at + 1] {
            case "ident": withIdent.append(said[at])
            // UTF-32 has four bytes for one; other encodings spell a letter out.
            case "working-tree-encoding": grows[said[at], default: 1] *= 8
            default: if said[at + 2] == "crlf" { grows[said[at], default: 1] *= 2 }
            }
        }
        guard !withIdent.isEmpty else { return grows }
        let marked = try marked()
        // Four bytes, "$Id$", become up to 71.
        for path in withIdent where marked.contains(path) { grows[path, default: 1] *= 18 }
        return grows
    }

    /// The files that have a place for `ident` to fill in.
    private static func marked(at folder: String, _ environment: [String: String]) throws -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-C", folder, "grep", "--cached", "--no-recurse-submodules", "--no-textconv", "-a", "-l", "-z", "-F", "-e", "$Id"]
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let said = try ChildProcess.run(process, timeout: 300)
        // 1: there are none.
        guard said.succeeded || (said.exitCode == 1 && !said.timedOut) else { throw MoveFailure("git couldn't search the agent's files") }
        return Set(said.output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }

    private static func looksLikeAttributes(_ name: Substring) -> Bool {
        guard name != ".gitattributes" else { return false }
        // Some disks leave out letters that can't be seen.
        let seen = String(String.UnicodeScalarView(name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint }))
        return seen.uppercased() == ".GITATTRIBUTES"
    }
}

/// The size of what a patch makes, read from the patch. Strict: git would take a number in more ways than
/// one, and more kinds of patches than the box makes. What Tako can't read for sure it doesn't let git apply.
enum MovePatch {
    /// The bytes it can add to a folder. Throws when its binary files are over `limit`, as they are or as
    /// they were: git keeps both in memory.
    static func size(_ file: URL, limit: Int) throws -> Int {
        let patch = try Data(contentsOf: file, options: .mappedIfSafe)
        return try patch.withUnsafeBytes { bytes in
            var lines = Lines(bytes), files = 0, made = 0, before = 0
            while let line = lines.next() {
                guard starts(line, "diff --git ") else { throw unreadable }
                files += 1
                // No copies or renames: Tako's own patches have none, and each would be a file for a hundred bytes.
                while let next = lines.peek(), headers.contains(where: { starts(next, $0) }) { _ = lines.next() }
                guard let next = lines.peek(), !starts(next, "diff --git ") else { continue }
                if next.elementsEqual("GIT binary patch".utf8) {
                    _ = lines.next()
                    guard let new = try binary(&lines) else { throw unreadable }
                    let old = try binary(&lines) ?? 0
                    (made, before) = (made + new, before + old)
                    guard made <= limit, before <= limit else {
                        throw MoveFailure("the agent's uncommitted changes are too large: Tako brings \(MoveLimits.size(limit)) home at most. Push the work, or delete large files that git doesn't need")
                    }
                } else {
                    for start in ["--- ", "+++ "] { guard let name = lines.next(), starts(name, start) else { throw unreadable } }
                    repeat { try skipHunk(&lines) } while lines.peek().map { starts($0, "@@ ") } ?? false
                }
            }
            return patch.count + files * 4096 + made
        }
    }

    /// What may stand between a file's first line and its changes.
    private static let headers = ["old mode ", "new mode ", "deleted file mode ", "new file mode ", "index "]

    private static func starts(_ line: Slice<UnsafeRawBufferPointer>, _ text: String) -> Bool { line.starts(with: text.utf8) }

    /// "@@ -3,4 +3,5 @@", then as many lines as that says.
    private static func skipHunk(_ lines: inout Lines) throws {
        let parts = lines.next().map { String(decoding: $0.prefix(100), as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false) } ?? []
        guard parts.count >= 4, parts[0] == "@@", parts[3] == "@@", var old = count(parts[1], "-"), var new = count(parts[2], "+") else { throw unreadable }
        while old > 0 || new > 0 {
            guard let line = lines.next() else { throw unreadable }
            switch line.first {
            // Git can be set up to leave the space out of an empty line.
            case nil, UInt8(ascii: " "): (old, new) = (old - 1, new - 1)
            case UInt8(ascii: "-"): old -= 1
            case UInt8(ascii: "+"): new -= 1
            case UInt8(ascii: "\\"): break
            default: throw unreadable
            }
            guard old >= 0, new >= 0 else { throw unreadable }
        }
        while let line = lines.peek(), line.first == UInt8(ascii: "\\") { _ = lines.next() }
    }

    /// The lines of "-3,4"; "-3" is one.
    private static func count(_ range: Substring, _ sign: Character) -> Int? {
        let numbers = range.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard range.first == sign, (1...2).contains(numbers.count), numbers.allSatisfy({ number($0) != nil }) else { return nil }
        return numbers.count == 2 ? number(numbers[1]) : 1
    }

    private static func number(_ digits: Substring) -> Int? {
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(digits), number < 1 << 40 else { return nil }
        return number
    }

    private static let unreadable = MoveFailure("Tako couldn't tell how large the agent's uncommitted changes are")

    /// The size of the file that a "literal" or "delta" line begins, whose lines end with an empty one;
    /// nil when something else is next.
    private static func binary(_ lines: inout Lines) throws -> Int? {
        guard let line = lines.peek(), let kind = ["literal ", "delta "].first(where: { starts(line, $0) }) else { return nil }
        _ = lines.next()
        guard let size = number(Substring(String(decoding: line.prefix(64), as: UTF8.self)).dropFirst(kind.count)) else { throw unreadable }
        let whole = kind == "literal " ? size : try size + delta(lines)
        while let line = lines.next(), !line.isEmpty {}
        return whole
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

        func peek() -> Slice<UnsafeRawBufferPointer>? {
            var lines = self
            return lines.next()
        }

        mutating func next() -> Slice<UnsafeRawBufferPointer>? {
            guard at < bytes.count, let base = bytes.baseAddress else { return nil }
            let start = at, end = memchr(base + start, 10, bytes.count - start).map { UnsafeRawPointer($0) - base } ?? bytes.count
            at = end + 1
            return bytes[start..<end]
        }
    }
}
