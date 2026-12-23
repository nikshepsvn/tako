import Foundation

/// Whether a box could read a project from GitHub without a sign-in. Asked before a box is started
/// for it: a clone that can't work would only say so after minutes, on a box that costs money.
enum GitHubAccess {
    enum Look: Equatable, Sendable {
        case open
        /// Private, or not there: GitHub says the same of both.
        case needsSignIn
        /// No answer, or one that says nothing about it. The start goes on.
        case unknown
    }

    static let seconds = 3.0

    /// Asks as somebody without an account: none of this Mac's git settings, sign-ins or prompts.
    /// Blocking.
    static func look(_ url: String, seconds: Double = GitHubAccess.seconds) -> Look {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Git.executable)
        process.arguments = ["-c", "credential.helper=", "ls-remote", "--quiet", url, "HEAD"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let kept = ProcessInfo.processInfo.environment.filter { name, _ in
            ["PATH", "TMPDIR", "DEVELOPER_DIR"].contains(name) || name.lowercased().hasSuffix("_proxy")
        }
        process.environment = kept.merging([
            // No ~/.netrc either.
            "HOME": "/var/empty", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
        ]) { $1 }
        guard let result = try? ChildProcess.run(process, capturesErrors: true, timeout: seconds) else { return .unknown }
        return read(succeeded: result.succeeded, timedOut: result.timedOut, errors: String(decoding: result.errors, as: UTF8.self))
    }

    static func read(succeeded: Bool, timedOut: Bool, errors: String) -> Look {
        if succeeded { return .open }
        guard !timedOut else { return .unknown }
        return ["could not read Username", "Authentication failed", "epository not found"].contains(where: errors.contains) ? .needsSignIn : .unknown
    }

    /// For Settings: which of the projects set to Cloud need it. Blocking.
    static func privateProjects(_ roots: Set<String>) -> [String] {
        roots.sorted().filter { root in
            CloudTransport.origin(of: root).flatMap(CloudTransport.httpsCloneURL).map { look($0) } == .needsSignIn
        }.map { ($0 as NSString).lastPathComponent }
    }

    static func settingsNote(_ projects: [String]) -> String? {
        guard !projects.isEmpty else { return nil }
        let isOne = projects.count == 1
        return "\(projects.joined(separator: ", ")) \(isOne ? "is" : "are") private on GitHub, so \(isOne ? "its box" : "their boxes") can't copy "
            + "\(isOne ? "it" : "them") until this is on."
    }
}

/// Puts the question about this Mac's GitHub sign-in when a start needs it. Agents started together
/// share one question; a yes is the setting itself, so it is also what Settings and the Run menu show.
@MainActor
final class GitHubConsent {
    /// Nil when nobody is there to answer.
    typealias Ask = @MainActor (String, String) async -> Bool

    struct Refusal: Error, Equatable, CustomStringConvertible {
        var description: String
    }

    static let allow = "Use My GitHub Sign-In", deny = "Not Now"

    var look: @Sendable (String) async -> GitHubAccess.Look = { url in
        TestHost.isActive ? .unknown : await Task.detached { GitHubAccess.look(url) }.value
    }
    var hasSignIn: @Sendable () async -> Bool = { await Task.detached { Vault.githubToken() != nil }.value }
    var isShared: () -> Bool = { CloudSettings.sharesGitHub }
    var share: () -> Void = { CloudSettings.sharesGitHub = true }

    /// Known to need no sign-in, while Tako runs.
    private var open: Set<String> = []
    private var asking: (url: String, task: Task<Bool, Never>)?
    private var waiting: Set<String> = []

    static func question(_ project: String) -> (title: String, text: String) {
        ("Let cloud boxes use your GitHub sign-in?",
         "GitHub shows \(project) only to people who are signed in, so its box can't copy it without a sign-in.\n\n"
            + "Boxes would get the token gh uses on this Mac. Any code that runs on a box can use it for everything it allows, "
            + "also in your other repositories.\n\n"
            + "A yes counts for all your cloud projects. You can turn it off in the Run menu or in Settings › Cloud.")
    }

    static func notAllowed(_ project: String) -> Refusal {
        Refusal(description: "GitHub shows \(project) only to people who are signed in, and boxes may not use this Mac's GitHub sign-in. No box was started for it. "
            + "Turn on '\(CloudSettings.githubTitle)' in the Run menu or in Settings › Cloud, then try again")
    }

    static func noSignIn(_ project: String) -> Refusal {
        Refusal(description: "GitHub shows \(project) only to people who are signed in, and gh on this Mac has no sign-in to give a box. No box was started for it. "
            + "Run gh auth login in a terminal, then try again")
    }

    /// Returns when the start may go on; throws why it can't. `agent` is told apart by its session,
    /// for `closed`.
    func settle(_ project: String, url: String, agent: String, ask: Ask?, note: (String) -> Void = { _ in }) async throws {
        guard !isShared(), !open.contains(url) else { return }
        switch await look(url) {
        case .open: open.insert(url); return
        case .unknown: return
        case .needsSignIn: break
        }
        // Turned on meanwhile, by hand or by another project's question.
        guard !isShared() else { return }
        guard let ask else { throw Self.notAllowed(project) }
        guard await hasSignIn() else { throw Self.noSignIn(project) }
        // Given up during the look: nobody waits for the answer.
        try Task.checkCancellation()
        waiting.insert(agent)
        defer { waiting.remove(agent) }
        while let asked = asking {
            let isYes = await asked.task.value
            if isShared() { return }
            if asked.url == url, !isYes { throw Self.notAllowed(project) }
        }
        guard !isShared() else { return }
        let (title, text) = Self.question(project)
        let task = Task {
            let isYes = await ask(title, text)
            if isYes { share() }
            asking = nil
            return isYes
        }
        asking = (url, task)
        guard await task.value else { throw Self.notAllowed(project) }
        note("Cloud boxes may use this Mac's GitHub sign-in from now on. You can turn that off in the Run menu or in Settings › Cloud.")
    }

    /// The agent's pane was closed: a question nobody waits for any more goes away.
    func closed(_ agent: String) {
        guard waiting.remove(agent) != nil, waiting.isEmpty else { return }
        asking?.task.cancel()
    }
}
