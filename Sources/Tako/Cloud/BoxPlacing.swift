import Foundation

/// A box chosen for one helper: its key in `boxes.json`, and whether it runs already.
struct BoxSlot: Codable, Equatable, Sendable {
    var key: String
    var isRunning: Bool
}

enum BoxPlacement: Equatable, Sendable {
    case box(BoxSlot)
    /// So many boxes are in use and full, and one more is possible: that takes the user's yes.
    /// In words as well, for when nobody can be asked.
    case full(Int, String)
    /// No box can take it, in words for the agent that asked.
    case refused(String)
}

/// Chooses the box each helper of a project goes to: the project's own first, then others.
/// Asked once per helper, just before it is launched. It keeps a place for that helper and
/// neither starts a box nor costs anything; the helper's pane does that, as for any cloud agent.
protocol BoxPlacing: Sendable {
    /// The most boxes one project can have, so the user is never asked about more.
    var mostBoxes: Int { get }
    func place(_ project: CloudProject, wanting: Int, atMost boxes: Int) async -> BoxPlacement
}

/// Every agent of a project on its one box.
struct OneBoxPlacing: BoxPlacing {
    let mostBoxes = 1

    func place(_ project: CloudProject, wanting: Int, atMost boxes: Int) async -> BoxPlacement {
        let key = project.key
        let runs = await Task.detached {
            let ledger = try? CloudFile.read(CloudSessions.directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
            return ledger?.runs.contains { $0.project == key && $0.isOpen(at: Date()) } ?? false
        }.value
        return .box(BoxSlot(key: key, isRunning: runs))
    }
}
