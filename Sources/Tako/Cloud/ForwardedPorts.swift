import AppKit

/// The ports of this Mac that lead to a box, for whoever has only the number. Read from the hook
/// listener's threads too, written on main.
enum ForwardedPorts {
    struct Entry: Equatable, Sendable {
        /// The port on the box.
        var remote: Int
        /// The name its pages are opened under, see `host(project:)`.
        var host: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var boxes: [String: [Int: Entry]] = [:]

    static func set(_ entries: [Int: Entry], box: String) { lock.withLock { boxes[box] = entries.isEmpty ? nil : entries } }
    static func entry(_ port: Int) -> Entry? { lock.withLock { boxes.values.lazy.compactMap { $0[port] }.first } }

    /// Pages from a box get a name of their own. Browsers keep cookies by host and not by port, so
    /// under `localhost` a box's server would be sent the cookies of every dev server on this Mac.
    /// Chromium, Chrome and Firefox take any `*.localhost` for this Mac, and dev servers that check
    /// the host (Vite, Next.js) accept it.
    static func host(project name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789")
        let words = name.lowercased().map { allowed.contains($0) ? $0 : "-" }
        let slug = String(words).split(separator: "-").joined(separator: "-").prefix(40).split(separator: "-").joined(separator: "-")
        return (slug.isEmpty ? "" : slug + "-") + "box.localhost"
    }
}

/// A dev server by its port on this Mac, wherever it runs: how it is named and opened.
struct DevServer: Equatable {
    let port: Int
    /// Set when it runs on a box.
    let box: ForwardedPorts.Entry?

    init(port: Int) {
        self.port = port
        box = ForwardedPorts.entry(port)
    }

    /// ":5173", or ":5173 → 5174" when the box's number was taken here.
    var label: String { ":" + (box.flatMap { $0.remote == port ? nil : "\($0.remote) → " } ?? "") + String(port) }

    var url: URL? { URL(string: "http://\(box?.host ?? "localhost"):\(port)") }

    var help: String {
        let address = "Open http://\(box?.host ?? "localhost"):\(port)"
        guard let box else { return address }
        return address + (box.remote == port ? " · runs on the box" : " · \(box.remote) on the box, \(port) here")
    }

    /// In the user's own browser: its front page, or `page` of it.
    @MainActor func openOutside(_ page: URL? = nil) {
        guard let target = page ?? url else { return }
        guard let box, target.port == port, var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else {
            NSWorkspace.shared.open(target)
            return
        }
        parts.host = box.host
        // Safari asks macOS for the name, and one before 26 may not know it.
        if #unavailable(macOS 26), let named = parts.url, let app = NSWorkspace.shared.urlForApplication(toOpen: named),
           Bundle(url: app)?.bundleIdentifier == "com.apple.Safari" { parts.host = "127.0.0.1" }
        if let url = parts.url { NSWorkspace.shared.open(url) }
    }
}
