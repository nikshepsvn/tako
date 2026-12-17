import Foundation

/// Per-project Local/Cloud choice and the cloud knobs. Default Local: nothing changes until a
/// project is switched (the Run menu), or `TAKO_CLOUD=1` forces every git project to Cloud.
enum CloudSettings {
    static let projectsKey = "cloudProjects"
    static let idleKey = "cloudIdleMinutes"

    static var forced: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD"] == "1" }
    /// `TAKO_CLOUD_TRANSPORT=ssh` skips mosh, for networks that drop UDP.
    static var sshOnly: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD_TRANSPORT"] == "ssh" }

    static var cloudRoots: Set<String> { Set(UserDefaults.standard.stringArray(forKey: projectsKey) ?? []) }
    /// Cheap check before any git work: with no project on Cloud, launches stay on the old path.
    static var anyCloud: Bool { forced || !cloudRoots.isEmpty }

    static func isCloud(projectRoot: String) -> Bool { forced || cloudRoots.contains(projectRoot) }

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
