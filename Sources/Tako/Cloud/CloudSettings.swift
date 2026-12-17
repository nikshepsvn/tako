import Foundation

/// Per-project Local/Cloud choice and the cloud knobs. Default Local: nothing changes until a
/// project is switched (the Run menu), or `TAKO_CLOUD=1` forces every git project to Cloud.
enum CloudSettings {
    static let projectsKey = "cloudProjects"
    static let idleKey = "cloudIdleMinutes"
    static let githubKey = "cloudGitHubSignIn"
    static let githubTitle = "Let Cloud Agents Use My GitHub Sign-In"

    static var forced: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD"] == "1" }
    /// `TAKO_CLOUD_TRANSPORT=ssh` skips mosh, for networks that drop UDP.
    static var sshOnly: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD_TRANSPORT"] == "ssh" }

    static var cloudRoots: Set<String> { Set(UserDefaults.standard.stringArray(forKey: projectsKey) ?? []) }
    /// Cheap check before any git work: with no project on Cloud, launches stay on the old path.
    static var anyCloud: Bool { forced || !cloudRoots.isEmpty }

    static func isCloud(projectRoot: String) -> Bool { forced || cloudRoots.contains(projectRoot) }

    /// Whether a new agent in `folder` runs in the cloud, by its project's setting. Asks Git, so
    /// call it off the main thread. When Git can't name the project, a folder inside a cloud
    /// project still counts as one: a mistake here must not start the agent on this Mac.
    static func isCloud(folder: String) -> Bool {
        if forced { return true }
        let roots = cloudRoots
        guard !roots.isEmpty else { return false }
        let path = expandTilde(folder)
        if let root = GitInspector.query(path)?.mainRoot, roots.contains(root) { return true }
        let resolved = CloudTransport.realPath(path)
        return roots.contains { root in [path, resolved].contains { $0 == root || $0.hasPrefix(root + "/") } }
    }

    /// Whether boxes get this Mac's `gh` sign-in (to clone private repositories and push). Off
    /// until the user turns it on: any code running on a box can read it.
    static var sharesGitHub: Bool {
        get { UserDefaults.standard.bool(forKey: githubKey) }
        set { UserDefaults.standard.set(newValue, forKey: githubKey) }
    }

    static func setCloud(_ on: Bool, projectRoot: String) {
        var roots = cloudRoots
        if on { roots.insert(projectRoot) } else { roots.remove(projectRoot) }
        UserDefaults.standard.set(roots.sorted(), forKey: projectsKey)
    }

    /// Minutes with no agent activity before Tako stops a project's box.
    static var idleMinutes: Int {
        let value = UserDefaults.standard.integer(forKey: idleKey)
        return value > 0 ? value : 20
    }
}
