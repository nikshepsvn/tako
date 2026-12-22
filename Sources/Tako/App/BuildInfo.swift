import Foundation

/// Which build this is: the commit, date and number scripts/stamp-build.sh wrote into Info.plist.
/// Every build says the same version until a release changes it, so the commit is what tells an
/// updated Tako from the one before.
struct BuildInfo: Equatable {
    var version: String
    /// Commits behind this build. Nil when the build couldn't count them.
    var number: String?
    /// Ends in "+" when the checkout had changes of its own.
    var commit: String?
    /// The day it was built, UTC.
    var date: String?

    init(_ info: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "?"
        number = info["TakoBuildNumber"] as? String
        commit = info["TakoCommit"] as? String
        date = info["TakoBuildDate"] as? String
    }

    static let current = BuildInfo(Bundle.main.infoDictionary ?? [:])

    /// "build 512 · 3678792abc · 2026-12-22".
    var detail: String {
        [number.map { "build \($0)" }, commit ?? "unknown commit", date].compactMap { $0 }.joined(separator: " · ")
    }

    var summary: String { "Tako \(version) · \(detail)" }
}
