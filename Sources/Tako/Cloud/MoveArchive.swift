import Foundation

/// How much a box may send home. What it says of itself is checked first, so that nothing is fetched
/// in vain; then each limit is kept here too, whatever it said.
struct MoveLimits: Sendable {
    /// Bytes of the parcel, and of what is in it.
    var zipped = 200_000_000
    var unpacked = 1_000_000_000
    /// Files and folders in it. An agent that edits a lot has tens of thousands in its file history.
    var entries = 200_000
    /// Stays free on this Mac's disk.
    var spare = 500_000_000
    /// Bytes that are free where a path is.
    var room: @Sendable (String) -> Int = MoveLimits.free

    @Sendable static func free(_ path: String) -> Int {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first counts what macOS clears when it is needed; some disks only know the second.
        return max(Int(values?.volumeAvailableCapacityForImportantUsage ?? 0), values?.volumeAvailableCapacity ?? 0)
    }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    /// Throws when the parcel is too big or this Mac too full. `files` is what the agent's folder takes.
    func check(zipped: Int, unpacked: Int, entries: Int, files: Int, root: String) throws {
        guard zipped >= 0, unpacked >= 0, entries >= 0, files >= 0 else { throw MoveFailure("the box didn't say how much it packed") }
        for (what, size, limit) in [("zipped", zipped, self.zipped), ("unpacked", unpacked, self.unpacked)] where size > limit {
            throw MoveFailure("its conversation and unpushed work are \(Self.size(size)) \(what), and Tako brings \(Self.size(limit)) home at most. Push the work, or delete large files that git doesn't need")
        }
        guard entries <= self.entries else {
            throw MoveFailure("its conversation and unpushed work are \(entries) files, and Tako brings \(self.entries) home at most")
        }
        // A tiny file takes a whole block of the disk.
        try check(files.addingReportingOverflow(zipped + 2 * (unpacked + entries * 4096)), root: root)
    }

    /// The same for the files alone, once git here can say what they take.
    func check(files: Int, root: String) throws { try check((files, false), root: root) }

    private func check(_ bytes: (partialValue: Int, overflow: Bool), root: String) throws {
        guard !bytes.overflow, bytes.partialValue <= left(root) else { throw tooFull(root, for: "the agent's \(Self.size(bytes.partialValue))") }
    }

    private func free(_ root: String) -> Int { min(room(root), room(FileManager.default.temporaryDirectory.path)) }

    /// Bytes a move may still fill.
    func left(_ root: String) -> Int { free(root) - spare }

    func tooFull(_ root: String, for what: String) -> MoveFailure {
        MoveFailure("this Mac has \(Self.size(max(0, free(root)))) free, too little for \(what) and some room to spare")
    }
}

/// tar and gzip, by the system's own tar.
enum MoveArchive {
    static func pack(_ folder: URL) throws -> Data {
        let file = folder.deletingLastPathComponent().appendingPathComponent("parcel")
        // Without the Mac's extra attributes, which Linux's tar complains about.
        try run("/usr/bin/tar", ["-czf", file.path, "--no-xattrs", "--no-mac-metadata", "-C", folder.path, "."], or: "the conversation couldn't be packed")
        return try Data(contentsOf: file)
    }

    /// Unpacks what a box sent into a new `folder`. Only plain files and folders are taken, and never
    /// more than `limit` bytes in `entries` files and folders: a small parcel can hold a very large file.
    static func unpack(_ data: Data, into folder: URL, limit: Int, entries: Int) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("parcel")
        try data.write(to: file)
        // tar adds a header to each and pads it, about 1 KB, and as much again for a long name.
        let most = limit + entries * 3072 + 10_000_000
        let script = #"/usr/bin/gzip -dc "$1" | /usr/bin/head -c "$2" | /usr/bin/tar -xf - --no-same-owner -C "$3""#
        try run("/bin/sh", ["-c", script, "sh", file.path, String(most), folder.path], or: "what the box sent couldn't be unpacked, or is larger than it said")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .linkCountKey, .fileSizeKey]
        guard let walk = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { throw MoveFailure("what the box sent couldn't be read") }
        var size = 0, count = 0
        for case let url as URL in walk {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isDirectory == true || (values.isRegularFile == true && values.linkCount == 1) else { throw MoveFailure("the box sent a link where a file belongs") }
            if url.lastPathComponent != "parcel" { (size, count) = (size + (values.fileSize ?? 0), count + 1) }
            guard size <= limit, count <= entries else { throw MoveFailure("what the box sent is larger than it said") }
        }
    }

    private static func run(_ program: String, _ arguments: [String], or why: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }
        guard try ChildProcess.run(process, capturesErrors: true, timeout: 300).succeeded else { throw MoveFailure(why) }
    }
}
