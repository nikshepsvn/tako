import Foundation
import os

/// The folder Tako gave this process.
enum OwnFolder {
    /// Set once, by the first line and checked (BrowserFolder), before any other thread asks.
    nonisolated(unsafe) static var path: String?

    /// Has it removed once this process is gone: until then Chromium writes in there, and starts
    /// helpers again that do. A small shell of its own waits for that, at most some seconds.
    static func removeOnceGone() {
        guard let path, access(path, F_OK) == 0 else { return }
        // Again, as time went by since it was checked.
        guard BrowserFolder.checked(path) == path else {
            return Logger(subsystem: "dev.tako.browser", category: "folder").error("Not removed, as it isn't Tako's: \(path, privacy: .private)")
        }
        let script = """
        n=0; while kill -0 "$1" && [ $n -lt 50 ]; do sleep 0.1; n=$((n+1)); done
        for n in 1 2 3 4 5 6 7 8 9 10; do rm -rf "$2"; sleep 0.1; [ -e "$2" ] || exit 0; done
        """
        var attributes: posix_spawnattr_t?, files: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        // Its own group, as this one's is killed; and none of the files that are open here.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_init(&files)
        for file: Int32 in 0...2 { posix_spawn_file_actions_addopen(&files, file, "/dev/null", O_RDWR, 0) }
        let words = ["/bin/sh", "-c", script, "sh", String(getpid()), path]
        var arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        let problem = posix_spawn(nil, "/bin/sh", &files, &attributes, &arguments, &environment)
        if problem != 0 { Logger(subsystem: "dev.tako.browser", category: "folder").error("Not removed: \(problem)") }
    }
}
