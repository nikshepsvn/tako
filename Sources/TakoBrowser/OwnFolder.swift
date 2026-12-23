import Foundation
import os

/// The folder Tako gave this process, which goes when this process does, however it ends.
enum OwnFolder {
    /// The small shell that waits to remove it.
    nonisolated(unsafe) private(set) static var remover: pid_t?

    /// Called before Chromium starts, as nothing started by a process that is ending can be relied on, and
    /// one that is killed starts nothing. The shell reads from a pipe only this process holds open.
    static func removeOnceGone(_ path: String) {
        var ends: [Int32] = [0, 0]
        guard BrowserFolder.checked(path) == path, pipe(&ends) == 0 else { return report("no folder of Tako's, or no pipe") }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        // Chromium's helpers may still write their last in there.
        let script = """
        trap '' HUP INT TERM; read -r end
        for n in 1 2 3 4 5 6 7 8 9 10; do problem=$(rm -rf "$1" 2>&1); sleep 0.1; [ -e "$1" ] || exit 0; done
        logger -p user.error -t tako-browser "Not removed: $problem"
        """
        var attributes: posix_spawnattr_t?, files: posix_spawn_file_actions_t?, pid: pid_t = 0
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&files)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&files)
            close(ends[0])
        }
        // Its own group, as this one's is killed; and none of the files that are open here.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_adddup2(&files, ends[0], 0)
        for file: Int32 in 1...2 { posix_spawn_file_actions_addopen(&files, file, "/dev/null", O_WRONLY, 0) }
        let words: [String] = ["/bin/sh", "-c", script, "sh", path]
        var arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { for word in arguments + environment { free(word) } }
        let problem = posix_spawn(&pid, "/bin/sh", &files, &attributes, &arguments, &environment)
        guard problem == 0 else { return report("error \(problem)") }
        // The other end stays open, and closes with this process.
        remover = pid
    }

    /// Tako removes it as well, when it is still there.
    private static func report(_ problem: String) {
        Logger(subsystem: "dev.tako.browser", category: "folder").error("Nothing waits to remove the folder: \(problem, privacy: .public)")
    }
}
