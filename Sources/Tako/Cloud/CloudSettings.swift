import CryptoKit
import Darwin
import Foundation

/// Per-project Local/Cloud choice and the cloud knobs. Default Local: nothing changes until a
/// project is switched (the Run menu), or `TAKO_CLOUD=1` forces every git project to Cloud.
enum CloudSettings {
    static let projectsKey = "cloudProjects"
    static let idleKey = "cloudIdleMinutes"
    static let githubKey = "cloudGitHubSignIn"
    static let dailyKey = "cloudDailyDollars"
    static let silentKey = "cloudSilentMinutes"
    static let setupKey = "cloudAgentSetup"
    static let setupTitle = "Send My Agent Setup to Cloud Boxes"
    static let envTitle = "Env Files for Cloud Agents…"
    static let githubTitle = "Let Cloud Agents Use My GitHub Sign-In"
    static let githubWarning = "Sends this Mac's gh sign-in to every cloud box, to clone private repositories and push. Any code that runs on a box can use it"
    /// Whether Claude on boxes can run on a `claude setup-token` token kept on this Mac. Off:
    /// Claude signs in once on each box, with its own sign-in. The screens and texts follow this.
    static let usesClaudeToken = false
    /// Ends every message about something cloud is missing.
    static let setupHint = "Set it up in Settings › Cloud"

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

    /// Whether boxes get the user's own CLAUDE.md, skills and the like (AgentSetup). On until
    /// turned off: it holds instructions, not secrets, and the pane says so the first time.
    static var sendsSetup: Bool {
        get { UserDefaults.standard.object(forKey: setupKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: setupKey) }
    }

    static func setCloud(_ on: Bool, projectRoot: String) {
        var roots = cloudRoots
        if on { roots.insert(projectRoot) } else { roots.remove(projectRoot) }
        UserDefaults.standard.set(roots.sorted(), forKey: projectsKey)
    }

    /// Minutes with no agent activity before Tako stops a project's box.
    static var idleMinutes: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: idleKey)
            return value > 0 ? value : 20
        }
        set { UserDefaults.standard.set(newValue, forKey: idleKey) }
    }

    /// Minutes an agent may claim to work while nothing on its box moves, before Tako stops it.
    static var silentMinutes: Int {
        let value = UserDefaults.standard.integer(forKey: silentKey)
        return value > 0 ? value : 60
    }

    /// Most dollars Tako's boxes may cost in one day on this Mac: about 27 hours of one box.
    static var dailyDollars: Double {
        get {
            let value = UserDefaults.standard.double(forKey: dailyKey)
            return value > 0 ? value : 1
        }
        set { UserDefaults.standard.set(newValue, forKey: dailyKey) }
    }

    static let raiseLimitHint = "You can raise it in Settings › Cloud."

    /// Names this Mac and Tako home in box labels: two Macs, or a dev build beside the app, never
    /// touch each other's boxes. A hash, so boat learns nothing about the machine from it.
    static let macID: String = {
        var uuid = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 5, tv_nsec: 0)
        // Fails only on a machine without one; the home folder then tells Macs apart on its own.
        _ = gethostuuid(&uuid, &wait)
        let digest = SHA256.hash(data: Data(uuid) + Data(ControlPaths.supportDirectory.path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    /// `cloud/` holds task text and box addresses: for this user only.
    static func makePrivateFolder(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) != 0o700 {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    static func dollars(_ value: Double) -> String { String(format: "$%.2f", value) }
}
