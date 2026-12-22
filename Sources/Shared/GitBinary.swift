import Foundation

/// The git to run. /usr/bin/git is Apple's stand-in: each call first works out where the
/// developer tools are and then starts the real one, 10 to 25 ms every time. This finds the real
/// one once, by the same rules, and falls back to the stand-in.
enum GitBinary {
    static let standIn = "/usr/bin/git"

    private static let resolver = Resolver(candidates: developerGits)

    /// The real git when it can be found, else /usr/bin/git.
    static var path: String { resolver.path ?? standIn }

    /// The real git, or nil when no developer tools are installed.
    static var installed: String? { resolver.path }

    /// Remembers the first candidate that can be run, and looks again when it has gone (Xcode
    /// moved or was updated). Finding none isn't remembered, so tools installed later are seen.
    final class Resolver: @unchecked Sendable {
        private let candidates: () -> [String]
        private let lock = NSLock()
        private var found: String?

        init(candidates: @escaping () -> [String]) { self.candidates = candidates }

        var path: String? {
            lock.lock()
            defer { lock.unlock() }
            let files = FileManager.default
            if let found, files.isExecutableFile(atPath: found) { return found }
            found = candidates().first { files.isExecutableFile(atPath: $0) }
            return found
        }
    }

    /// In the order Apple's stand-in looks: DEVELOPER_DIR, the folder `xcode-select` chose, then
    /// the two default places.
    private static func developerGits() -> [String] {
        let chosen = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")
        return gits(developerDir: ProcessInfo.processInfo.environment["DEVELOPER_DIR"], chosen: chosen)
    }

    static func gits(developerDir: String?, chosen: String?) -> [String] {
        let folders = [developerDir, developerDir.map { $0 + "/Contents/Developer" }, chosen,
                       "/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"]
        return folders.compactMap { $0 }.filter { $0.hasPrefix("/") }.map { $0 + "/usr/bin/git" }
    }
}
