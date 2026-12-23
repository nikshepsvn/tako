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
    private struct Box {
        var entries: [Int: Entry]
        var project: String
        var agents: Set<UUID>
        /// The cloud browser's own, by this Mac's port: the box's. On nobody's card.
        var browsers: [Int: Int]
    }
    nonisolated(unsafe) private static var boxes: [String: Box] = [:]

    /// `box`'s forwards by this Mac's port, its project's key and the agents on it.
    static func set(_ entries: [Int: Entry], box: String, project: String = "", agents: Set<UUID> = [], browsers: [Int: Int] = [:]) {
        lock.withLock { boxes[box] = entries.isEmpty && browsers.isEmpty ? nil : Box(entries: entries, project: project, agents: agents, browsers: browsers) }
    }

    /// Whether what answers on this Mac's port is a box's, opened by the user or for a cloud browser.
    static func leadsAway(_ port: Int) -> Bool { lock.withLock { boxes.values.contains { $0.entries[port] != nil || $0.browsers[port] != nil } } }

    /// This Mac's port that leads to `remote` on that box for its browser alone.
    static func browsers(for remote: Int, box: String) -> Int? { lock.withLock { boxes[box]?.browsers.first { $0.value == remote }?.key } }

    static func entry(_ port: Int) -> Entry? { lock.withLock { boxes.values.lazy.compactMap { $0.entries[port] }.first } }

    /// This Mac's port that leads to `remote` on that box.
    static func local(for remote: Int, box: String) -> Int? {
        lock.withLock { boxes[box]?.entries.first { $0.value.remote == remote }?.key }
    }

    /// Whether this Mac's port is a forward of that box, and not of another one or of nobody.
    static func leads(_ local: Int, to box: String) -> Bool { lock.withLock { boxes[box]?.entries[local] != nil } }

    /// The box's port that this Mac's port leads to.
    static func boxPort(_ local: Int) -> BoxPort? {
        lock.withLock { boxes.lazy.compactMap { id, box in box.entries[local].map { BoxPort(box: id, remote: $0.remote) } }.first }
    }

    /// The box an agent runs on, while any of that box's ports is open here.
    static func box(agent id: UUID) -> String? { lock.withLock { boxes.first { !$0.value.entries.isEmpty && $0.value.agents.contains(id) }?.key } }

    /// The project's box, the same way; nil when it has several, where only the agent tells which.
    static func box(project key: String) -> String? {
        lock.withLock {
            let found = boxes.filter { !$0.value.entries.isEmpty && $0.value.project == key }
            return found.count == 1 ? found.first?.key : nil
        }
    }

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

/// A port an agent on a box listens on that isn't open on this Mac: nothing here leads to it.
struct BoxPort: Hashable, Sendable {
    var box: String
    /// The port on the box.
    var remote: Int

    var label: String { ":\(remote)" }
    var help: String { "Runs on the box. Click to open it on this Mac" }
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
