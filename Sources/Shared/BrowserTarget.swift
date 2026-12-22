import Foundation

/// What an agent asks Tako's browser to open: a URL, an address as typed in the bar, or a path to
/// a local file (an HTML artifact). Paths are resolved here, in the caller's directory, because
/// the app doesn't know where the agent was standing.
enum BrowserTarget {
    /// A `file://` URL when `raw` names an existing file, nil otherwise (it's a web address).
    static func fileURL(_ raw: String, cwd: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("file://") { return URL(string: text) }
        guard !text.contains("://") else { return nil }
        let expanded = (text as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : (cwd as NSString).appendingPathComponent(expanded)
        let standardized = (path as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: standardized)
    }

    /// The address to send the app: the file's URL when it's a local file, else `raw` as given.
    static func address(_ raw: String, cwd: String) -> String {
        fileURL(raw, cwd: cwd)?.absoluteString ?? raw.trimmingCharacters(in: .whitespaces)
    }

    /// What an agent asked to see: the address to open, or why it can't be. A path that isn't there
    /// is an error, never a web address or a search, so the user is not shown some other page
    /// while the agent says it opened theirs.
    static func resolve(_ raw: String, cwd: String) -> Result<String, MCPToolError> {
        func refuse(_ message: String) -> Result<String, MCPToolError> { .failure(MCPToolError(message: message)) }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return refuse("pass target: a URL, or a path to a file") }
        let lower = text.lowercased()
        if lower.hasPrefix("file://") {
            guard let path = URL(string: text)?.path, !path.isEmpty else { return refuse("\(text) isn't a valid file URL; pass the file's path") }
            return local(path) { text }
        }
        if text.contains("://") || lower.hasPrefix("about:") {
            guard let url = URL(string: text), isAllowed(url) else { return refuse("can't open \(text): pass an http(s) address or a path to a file") }
            return .success(text)
        }
        if let file = fileURL(text, cwd: cwd) { return .success(file.absoluteString) }
        // ":3000/admin" is the dev server on that port.
        if text.hasPrefix(":"), text.dropFirst().first?.isNumber == true { return .success("http://localhost" + text) }
        if !looksLikePath(text), looksLikeHost(text) { return .success(text) }
        let expanded = (text as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : (cwd as NSString).appendingPathComponent(expanded)
        return local((path as NSString).standardizingPath) { URL(fileURLWithPath: path).absoluteString }
    }

    private static func local(_ path: String, _ address: () -> String) -> Result<String, MCPToolError> {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .failure(MCPToolError(message: "no file at \(path). Check the path, or for a web page pass its full address (https://…)"))
        }
        guard !isDirectory.boolValue else {
            return .failure(MCPToolError(message: "\(path) is a folder. Pass a file in it, or serve it with start_server and open that address"))
        }
        return .success(address())
    }

    private static func looksLikePath(_ text: String) -> Bool {
        if text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix(".") { return true }
        // "report.html" could be a host, but an agent means the file; a scheme says otherwise.
        return !text.contains(":") && ["html", "htm", "pdf", "svg", "md", "png", "jpg"].contains((text as NSString).pathExtension.lowercased())
    }

    /// "localhost:3000", ":3000", "example.com/docs": the part before the first slash names a host.
    private static func looksLikeHost(_ text: String) -> Bool {
        guard !text.contains(where: \.isWhitespace), let host = text.split(separator: "/").first else { return false }
        return host.contains(".") || host.contains(":") || host == "localhost"
    }

    /// Only pages are opened this way: no javascript:, data: or custom schemes.
    static func isAllowed(_ url: URL) -> Bool {
        ["http", "https", "file", "about"].contains(url.scheme?.lowercased() ?? "")
    }
}
