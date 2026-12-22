import AppKit

/// The Run menu's items about what cloud boxes cost: the size of this project's box, and one click
/// that raises today's limit. Both are the user's alone; no tool or agent can reach them.
@MainActor
enum CloudMenu {
    static func items(projectRoot root: String) -> [NSMenuItem] {
        [sizes(root), raise()]
    }

    private static func sizes(_ root: String) -> NSMenuItem {
        let key = CloudProject(root: root, name: (root as NSString).lastPathComponent).key
        let chosen = CloudSettings.boxSizes[key] ?? .standard
        let menu = NSMenu()
        for size in BoxSize.allCases {
            let title = "\(size.name): \(size.facts)" + (size.plan.map { " (\($0))" } ?? "")
            let item = ClosureItem(title) { CloudSettings.setBoxSize(size, project: key) }
            item.state = size == chosen ? .on : .off
            menu.addItem(item)
        }
        let item = NSMenuItem(title: "Cloud Box Size", action: nil, keyEquivalent: "")
        item.toolTip = "For this project. A running box changes size the next time it starts"
        item.submenu = menu
        return item
    }

    private static func raise() -> NSMenuItem {
        let now = CloudSettings.todaysDollars
        let item = ClosureItem("Raise Today's Cloud Limit to \(CloudSettings.dollars(CloudSettings.raisedLimit()))") {
            if CloudSettings.raiseToday(from: now) != nil { CloudSessions.active?.limitChanged() }
        }
        item.toolTip = "Until midnight, all cloud boxes together may cost that much instead of \(CloudSettings.dollars(now))"
        return item
    }
}

/// A menu item that does one thing, without a target to keep alive beside it.
private final class ClosureItem: NSMenuItem {
    private let work: @MainActor () -> Void

    init(_ title: String, _ work: @escaping @MainActor () -> Void) {
        self.work = work
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { MainActor.assumeIsolated { work() } }
}
