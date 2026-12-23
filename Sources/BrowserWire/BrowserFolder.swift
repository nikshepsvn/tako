import Foundation

/// The folder Tako makes for each run of the cloud browsers' process, which goes with everything in it.
enum BrowserFolder {
    private static let prefix = "tako-cloud-browser-"

    static func new() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString) }

    /// The real path of `path` when it is such a folder, and nil for anything else: what is removed
    /// must be one of these, whatever came in over the pipe. A folder of the user's own, not a link to
    /// one, directly in their temporary folder and under a name only `new` gives.
    static func checked(_ path: String, temporary: String = NSTemporaryDirectory()) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !parts.contains(".."), let name = parts.last.map(String.init), name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return nil }
        guard let real = resolved(path), let folder = resolved(temporary), folder != "/", real == folder + "/" + name else { return nil }
        return real
    }

    private static func resolved(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
