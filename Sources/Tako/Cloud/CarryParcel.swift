import CryptoKit
import Foundation

/// One file on its way from this Mac to a box.
struct CarryFile: Equatable, Sendable {
    /// Relative to the folder it goes into: the checkout, or the box's home.
    var path: String
    var contents: Data
    var mode: Int

    /// A path that stays inside its folder and fits on one line of a parcel's index.
    static func isSafePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && path.utf8.count < 900
            && !path.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
            && !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }
}

/// What travels to a box in one piece: a tar whose entries have names of Tako's own making, so
/// that nothing in a file's name matters on the way. Files are listed in `index`, one line each,
/// "<sha256> <mode> <path>", with their contents in `f/<sha256>`, once for files that are the same.
struct CarryParcel: Equatable, Sendable {
    enum Kind: String, Sendable { case work, setup, env }

    var kind: Kind
    var data: Data

    init(kind: Kind, files: [CarryFile]) {
        let files = files.sorted { $0.path < $1.path }
        var index = "", contents: [(name: String, contents: Data)] = [], seen: Set<String> = []
        for file in files {
            let hash = Self.hex(file.contents)
            index += "\(hash) \(String(file.mode, radix: 8)) \(file.path)\n"
            if seen.insert(hash).inserted { contents.append(("f/" + hash, file.contents)) }
        }
        self.init(kind: kind, entries: [("index", Data(index.utf8))] + contents)
    }

    init(kind: Kind, entries: [(name: String, contents: Data)]) {
        self.kind = kind
        data = Self.tar(entries)
    }

    /// Names these contents, to tell whether a box has them.
    var digest: String { Self.hex(data) }

    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// ustar, readable by this user only.
    private static func tar(_ entries: [(name: String, contents: Data)]) -> Data {
        var out = Data()
        for entry in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) { header.replaceSubrange(offset..<(offset + text.utf8.count), with: Array(text.utf8)) }
            put(entry.name, at: 0)
            put("0000600", at: 100)
            put("0000000", at: 108)
            put("0000000", at: 116)
            put(String(format: "%011o", entry.contents.count), at: 124)
            put("00000000000", at: 136)
            put("        ", at: 148)
            put("0", at: 156)
            put("ustar", at: 257)
            put("00", at: 263)
            put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }), at: 148)
            header[154] = 0
            out.append(contentsOf: header)
            out.append(entry.contents)
            out.append(Data(count: (512 - entry.contents.count % 512) % 512))
        }
        out.append(Data(count: 1024))
        return out
    }
}

/// Takes parcels to a box through the provider's own command API, as standard input, which boat
/// keeps in no history (https://docs.boat.dev/api/v1.md: at most 5 MB of it per command). They wait
/// in the box's RAM until its setup script unpacks them.
struct CarryUpload: Sendable {
    /// Per request, before base64 makes it a third longer.
    static let chunk = 2_250_000

    var provider: BoxProvider
    var boxID: String
    var retry = BoxRetry()

    /// One copy for all the agents that start together: BoxCarry leaves its parts for the others.
    func share(_ parcel: CarryParcel) async throws -> String {
        try await send(parcel, session: BoxCarry.sharedFolder(parcel.kind, parcel.digest)) + ":shared"
    }

    /// Returns what the setup script needs to know: "<kind>:<sha256>:<number of parts>".
    func send(_ parcel: CarryParcel, session: String) async throws -> String {
        let folder = "\"${TAKO_SHM_DIR:-/dev/shm}/tako-carry/\(session)/\(parcel.kind.rawValue)\""
        var part = 0
        var rest = parcel.data[...]
        while !rest.isEmpty {
            part += 1
            let text = Data(rest.prefix(Self.chunk)).base64EncodedString()
            rest = rest.dropFirst(Self.chunk)
            // Sending a part again replaces it, and the first one clears what an earlier try left.
            let command = "umask 077; " + (part == 1 ? "rm -rf \(folder); " : "") + "mkdir -p \(folder) && base64 -d > \(folder)/part.\(part)"
            let result = try await retry { try await provider.run(boxID, command: command, env: [:], stdin: text, timeoutSeconds: 120) }
            guard result.succeeded else {
                let said = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw BoxError.command("the box didn't take them" + (result.timedOut ? " in time" : said.isEmpty ? "" : ": \(said.suffix(200))"))
            }
        }
        return "\(parcel.kind.rawValue):\(parcel.digest):\(part)"
    }
}
