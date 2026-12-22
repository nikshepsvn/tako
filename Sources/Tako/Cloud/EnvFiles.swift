import Foundation

/// A project's env files that git doesn't have: what an agent needs to run the project and a clone
/// lacks. Everything shown or logged about one is its path and how many variables it sets.
struct EnvFile: Equatable, Sendable {
    /// Relative to the checkout.
    var path: String
    var contents: Data

    /// Lines that set a variable.
    var variables: Int {
        String(decoding: contents, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { $0.range(of: #"^\s*(export\s+)?[A-Za-z_][A-Za-z0-9_.]*\s*="#, options: .regularExpression) != nil }.count
    }

    /// By its name or a folder's: the user ticks these on purpose or not at all.
    var looksLikeProduction: Bool {
        let words = path.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words.contains { ["prod", "production", "live", "keys"].contains($0) }
    }

    var summary: String { "\(path) (\(variables) variable\(variables == 1 ? "" : "s"))" }
}

enum EnvFiles {
    /// Larger than this is something else under an env file's name.
    static let limit = 256 * 1024
    private static let skippedFolders: Set<String> = [
        "node_modules", ".git", ".claude", ".tako", "dist", "build", "out", "target", "vendor", "coverage", "DerivedData",
        ".next", ".nuxt", ".output", ".svelte-kit", ".turbo", ".cache", ".venv", "venv", "__pycache__", "bower_components",
    ]
    /// Files that show which variables exist, without values, and leftovers of editing one.
    private static let skippedEndings: Set<String> = [
        "example", "sample", "template", "tmpl", "tpl", "dist", "default", "defaults", "schema", "bak", "backup", "old", "orig", "swp", "swo", "save", "tmp",
    ]

    /// `.env`, `.env.<anything>`, `<anything>.env` and Wrangler's `.dev.vars`, but no examples.
    static func isEnvName(_ name: String) -> Bool {
        let name = name.lowercased()
        guard !name.hasSuffix("~") else { return false }
        let isEnv = name == ".env" || name.hasPrefix(".env.") || name.hasSuffix(".env") || name == ".dev.vars" || name.hasPrefix(".dev.vars.")
        return isEnv && !name.split(separator: ".").contains { skippedEndings.contains(String($0)) }
    }

    /// Every env file in the checkout at `root` that git doesn't track, and the ones that can't go.
    /// Nil when git can't say. Blocking.
    static func find(in root: String, home: String = NSHomeDirectory()) -> (files: [EnvFile], leftOut: [LeftOut])? {
        // `--directory` names an ignored folder without walking it: node_modules costs nothing.
        guard let ignored = Git.run(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"], at: root, trim: false),
              let untracked = Git.run(["ls-files", "-z", "--others", "--exclude-standard"], at: root, trim: false) else { return nil }
        let paths = Set((ignored + untracked).split(separator: "\0").map(String.init)).sorted()
        var files: [EnvFile] = []
        var leftOut: [LeftOut] = []
        for path in paths where isEnvName((path as NSString).lastPathComponent) && !path.hasSuffix("/") {
            guard !path.split(separator: "/").dropLast().contains(where: { skippedFolders.contains(String($0)) }) else { continue }
            guard CarryFile.isSafePath(path) else {
                leftOut.append(LeftOut(path: BoxText.printable(path), why: "a name Tako can't send"))
                continue
            }
            // A link is common in worktrees; it counts only when it ends at an env file too.
            let real = CloudTransport.realPath((root as NSString).appendingPathComponent(path))
            guard isEnvName((real as NSString).lastPathComponent), !CarrySecrets.isCredentialPlace(real, home: home) else {
                leftOut.append(LeftOut(path: path, why: "a link to something else"))
                continue
            }
            let attributes = try? FileManager.default.attributesOfItem(atPath: real)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else { continue }
            guard let size = attributes?[.size] as? Int, size <= limit else {
                leftOut.append(LeftOut(path: path, why: "over \(limit / 1024) KB"))
                continue
            }
            guard let contents = FileManager.default.contents(atPath: real) else {
                leftOut.append(LeftOut(path: path, why: "can't be read"))
                continue
            }
            files.append(EnvFile(path: path, contents: contents))
        }
        return (files, leftOut)
    }
}

/// What the user answered about a project's env files, by path.
struct EnvChoice: Codable, Equatable, Sendable {
    var send: Set<String> = []
    var keep: Set<String> = []

    /// What goes without asking, and what nobody has been asked about yet.
    static func sort(_ found: [EnvFile], by choice: EnvChoice?) -> (send: [EnvFile], new: [EnvFile]) {
        let choice = choice ?? EnvChoice()
        return (found.filter { choice.send.contains($0.path) && !choice.keep.contains($0.path) },
                found.filter { !choice.send.contains($0.path) && !choice.keep.contains($0.path) })
    }

    /// The choice after an answer about `asked`: what wasn't picked is a no.
    func answered(asked: [String], picked: Set<String>) -> EnvChoice {
        var next = self
        for path in asked {
            if picked.contains(path) { next.send.insert(path); next.keep.remove(path) } else { next.keep.insert(path); next.send.remove(path) }
        }
        return next
    }
}

/// `cloud/carry.json`: the answers per project, and what each box was last given (hashes only), so
/// nothing is sent twice.
struct CarryRecord: Codable, Equatable, Sendable {
    static let file = "carry.json"

    var env: [String: EnvChoice] = [:]
    /// "<box> <kind>" → the digest of the parcel it unpacked last.
    var sent: [String: String] = [:]
    /// The user has been told that their agent setup goes to boxes.
    var saidSetup: Bool?

    static func read(_ directory: URL) throws -> CarryRecord {
        try CloudFile.read(directory.appendingPathComponent(file), empty: CarryRecord())
    }

    func write(_ directory: URL) throws {
        try CloudSettings.makePrivateFolder(directory)
        let url = directory.appendingPathComponent(Self.file)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func key(_ box: String, _ kind: CarryParcel.Kind) -> String { "\(box) \(kind.rawValue)" }
}
