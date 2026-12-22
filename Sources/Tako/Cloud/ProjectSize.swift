import Foundation

/// How big a project is on GitHub, for the pane while a box clones it: the first clone of a large
/// one takes minutes, and its size says why.
enum ProjectSize {
    /// What the setup script says it is doing then.
    static let cloneStep = "Cloning the project"

    static func cloning(_ bytes: Int?) -> String {
        "Copying the project to the box" + (bytes.map { " (\(LocalWork.size($0)) on GitHub)" } ?? "")
    }

    /// Asks GitHub with this Mac's own `gh`, if the user lets cloud agents use its sign-in. Nil when
    /// that can't be known. Blocking.
    static func onGitHub(_ url: String) -> Int? {
        guard CloudSettings.sharesGitHub, !TestHost.isActive, let name = repository(url), let gh = Vault.githubCLI else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["api", "repos/" + name, "--jq", ".size"]
        guard let result = try? ChildProcess.run(process, timeout: 15), result.succeeded else { return nil }
        return bytes(String(decoding: result.output, as: UTF8.self))
    }

    /// GitHub counts in KB, and says 0 for one it hasn't measured yet.
    static func bytes(_ said: String) -> Int? {
        Int(said.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0 > 0 ? $0 * 1000 : nil }
    }

    /// "owner/name" of a clone's address on github.com, which is always the https one.
    static func repository(_ url: String) -> String? {
        let start = "https://github.com/"
        guard url.hasPrefix(start) else { return nil }
        let parts = url.dropFirst(start.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
        return [parts[0], name].allSatisfy(CloudTransport.isSafePathPart) ? parts[0] + "/" + name : nil
    }
}
