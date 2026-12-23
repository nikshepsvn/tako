import Foundation
import XCTest
@testable import Tako

/// A throwaway repository `root` on main with one commit, for tests that need real git.
final class GitFixture {
    let folder: String
    var root: String { folder + "/repo" }

    /// Nothing the user or a CI runner has set up for git, such as filters, signing or hooks. For
    /// the whole process, as the app's own git calls take their environment from it.
    private static let shutsOutOtherSettings: Void = {
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_SYSTEM", "/dev/null", 1)
    }()

    /// A scene whose closures hold it is never let go of, and its folder would stay on this Mac.
    nonisolated(unsafe) private static var folders: Set<String> = []
    private static let lock = NSLock()
    private static let cleansUpAtTheEnd: Void = {
        atexit { GitFixture.folders.forEach { try? FileManager.default.removeItem(atPath: $0) } }
    }()

    init() throws {
        Self.shutsOutOtherSettings
        Self.cleansUpAtTheEnd
        let made = NSTemporaryDirectory() + "git-fixture-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: made + "/repo", withIntermediateDirectories: true)
        // Git reports real paths (/private/var for /var).
        let folder = WorktreeJanitor.canonical(made)
        self.folder = folder
        Self.lock.withLock { _ = Self.folders.insert(folder) }
        git(root, "init", "-q", "-b", "main")
        git(root, "config", "user.name", "t")
        git(root, "config", "user.email", "t@example.invalid")
        git(root, "config", "commit.gpgsign", "false")
        commit(root, "a.txt")
    }

    deinit {
        try? FileManager.default.removeItem(atPath: folder)
        Self.lock.withLock { _ = Self.folders.remove(folder) }
    }

    @discardableResult
    func git(_ directory: String, _ arguments: String..., file: StaticString = #filePath, line: UInt = #line) -> String {
        let result = gitResult(["-C", directory] + arguments, timeout: 60)
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.reason)", file: file, line: line)
        return result.output
    }

    func write(_ directory: String, _ name: String, _ text: String) {
        let path = (directory as NSString).appendingPathComponent(name)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        XCTAssertNoThrow(try text.write(toFile: path, atomically: true, encoding: .utf8))
    }

    /// Commits `name`, holding its own name (or `text`).
    func commit(_ directory: String, _ name: String, _ text: String? = nil) {
        write(directory, name, text ?? name + "\n")
        git(directory, "add", "-A")
        git(directory, "commit", "-q", "-m", "add \(name)")
    }

    func worktree(_ name: String, branch: String? = nil, from start: String = "HEAD") -> String {
        let path = folder + "/" + name
        git(root, "worktree", "add", "-q", "-b", branch ?? "tako/\(name)", path, start)
        return path
    }

    /// A bare origin holding main. origin/HEAD isn't set, as in a repository made here and pushed.
    @discardableResult
    func addOrigin() -> String {
        let origin = folder + "/origin.git"
        git(root, "init", "-q", "--bare", "-b", "main", origin)
        git(root, "remote", "add", "origin", origin)
        git(root, "push", "-q", "origin", "main")
        return origin
    }

    /// Someone else pushes `count` commits to origin's main; they are fetched, but local main stays.
    func originMovesAhead(_ count: Int) {
        let other = folder + "/other-" + UUID().uuidString
        git(folder, "clone", "-q", folder + "/origin.git", other)
        git(other, "config", "user.name", "o")
        git(other, "config", "user.email", "o@example.invalid")
        for index in 1...count { commit(other, "upstream-\(index)-\(UUID().uuidString.prefix(4)).txt") }
        git(other, "push", "-q", "origin", "HEAD:main")
        git(root, "fetch", "-q", "origin")
    }
}
