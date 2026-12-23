import CryptoKit
import Foundation

/// Where node and the pinned chrome-devtools-mcp are on this Mac. What a box drives runs only as the
/// very files Tako was made with, and never outside its sandbox.
actor CloudBrowserProgram {
    static let shared = CloudBrowserProgram()
    private var node: String?

    func find() async -> Result<CloudBrowserHelper.Program, MCPToolError> {
        let known = node.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        let result = await Task.detached(priority: .userInitiated) {
            let folders = (InstalledAgents.loginPATH() ?? "/opt/homebrew/bin:/usr/local/bin").split(separator: ":").map(String.init)
            return Self.locate(node: known, folders: folders, cache: NpxCache.directory, hash: chromeDevtoolsMCPHash)
        }.value
        if case .success(let program) = result { node = program.node }
        return result
    }

    static func locate(node known: String?, folders: [String], cache: URL, hash: String) -> Result<CloudBrowserHelper.Program, MCPToolError> {
        func program(_ name: String) -> String? {
            folders.map { ($0 as NSString).appendingPathComponent(name) }.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        let path = ["PATH": folders.joined(separator: ":")]
        // A version manager's `node` may be a script that finds the real one; ask it.
        let everything = ProcessInfo.processInfo.environment.merging(path) { $1 }
        guard let node = known ?? program("node").flatMap({ output(of: $0, ["-p", "process.execPath"], everything, seconds: 20) }), !node.isEmpty else {
            return .failure(MCPToolError(message: "the browser needs Node.js on the user's Mac, which Tako didn't find there"))
        }
        let package = chromeDevtoolsMCP, version = package.split(separator: "@").last.map(String.init) ?? ""
        func script() -> String? { NpxCache.cachedBin(name: "chrome-devtools-mcp", version: version, cache: cache) }
        if script() == nil, let npx = program("npx") {
            // npx downloads it to where local agents have it too, and runs `true` in its place.
            _ = output(of: npx, ["-y", "--ignore-scripts", "--package=" + package, "--", "true"],
                       downloading.merging(path) { $1 }.merging(["npm_config_cache": cache.deletingLastPathComponent().path]) { $1 }, seconds: 75)
        }
        guard let script = script() else {
            return .failure(MCPToolError(message: "the user's Mac couldn't download \(package), which drives the browser. Try again once it is online"))
        }
        // Every time: whatever runs as the user can write there.
        guard let folder = script.range(of: "/node_modules/chrome-devtools-mcp/").map({ String(script[..<$0.upperBound].dropLast()) }), digest(of: folder) == hash else {
            return .failure(MCPToolError(message: "the copy of \(package) on the user's Mac isn't the one Tako knows, so it wasn't run and there is no browser. "
                                             + "The user can delete ~/.npm/_npx, and Tako downloads it again"))
        }
        return .success(CloudBrowserHelper.Program(node: node, script: script))
    }

    /// Enough to reach npm's registry the way the user does, and none of the tokens Tako was started with.
    private static var downloading: [String: String] {
        let names: Set<String> = ["HOME", "TMPDIR", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY"]
        return ProcessInfo.processInfo.environment.filter { names.contains($0.key.uppercased()) }
    }

    /// As scripts/browser-mcp-tools.sh prints it: a hash over each file's hash and path, in the order
    /// of the paths. nil when there is anything but folders and files.
    static func digest(of folder: String) -> String? {
        var paths: [String] = []
        guard let files = FileManager.default.enumerator(atPath: folder) else { return nil }
        for case let path as String in files {
            switch files.fileAttributes?[.type] as? FileAttributeType {
            case .typeDirectory?: continue
            case .typeRegular?: paths.append(path)
            default: return nil
            }
        }
        var all = SHA256()
        for path in paths.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            guard let data = FileManager.default.contents(atPath: folder + "/" + path) else { return nil }
            all.update(data: Data((hex(SHA256.hash(data: data)) + "  ./" + path + "\n").utf8))
        }
        return hex(all.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private static func output(of program: String, _ arguments: [String], _ environment: [String: String], seconds: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment
        guard let result = try? ChildProcess.run(process, timeout: seconds), result.succeeded else { return nil }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
