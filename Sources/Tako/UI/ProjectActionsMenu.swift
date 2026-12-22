import AppKit

/// The sidebar footer's Run menu: the selected session's project actions (tests, dev server,
/// build), rebuilt each time it opens.
@MainActor
final class ProjectActionsMenu: NSObject, NSMenuDelegate {
    private let store: SessionStore
    private let menu = NSMenu(title: "Actions")
    private var cloudItems: [NSMenuItem] = []
    private let carry = CarryMenu()

    init(store: SessionStore) {
        self.store = store
        super.init()
        menu.delegate = self
    }

    /// Opens under the pointer, where the Run button was just clicked.
    func popUp() {
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let actions = store.projectActions(for: store.selected)
        if actions.isEmpty {
            let empty = NSMenuItem(title: store.selected == nil ? "Select a terminal first" : "No actions for this project", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for (index, action) in actions.enumerated() {
            let item = NSMenuItem(title: action.name, action: #selector(runAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
            item.toolTip = action.command
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let help = NSMenuItem(title: "Add actions in .tako.json", action: nil, keyEquivalent: "")
        help.isEnabled = false
        menu.addItem(help)
        addCloudItems()
        // What is set up was looked up when the menu last opened; look again, and correct the open
        // menu if that changed.
        Task { @MainActor [weak self] in
            let cloud = CloudAvailability.shared
            let before = (cloud.isKnown, cloud.isReady)
            await cloud.refresh()
            // Unchanged items stay: one may be under the pointer.
            if before != (cloud.isKnown, cloud.isReady) { self?.addCloudItems() }
        }
    }

    /// Where the project's new agents run (this Mac, or the project's cloud box), and what its box
    /// may use. Until cloud is set up only the way there shows, beside the switch of a project
    /// that is set to Cloud, to switch it back.
    private func addCloudItems() {
        cloudItems.filter { menu.items.contains($0) }.forEach(menu.removeItem)
        cloudItems = []
        let cloud = CloudAvailability.shared
        guard cloud.isKnown else { return }
        if let root = store.selected?.git?.mainRoot, cloud.isReady || CloudSettings.isCloud(projectRoot: root) {
            cloudItems = [.separator()] + projectCloudItems(root)
        }
        if cloud.isReady || CloudSessions.active != nil {
            let boxes = NSMenuItem(title: "Cloud Boxes…", action: #selector(AppDelegate.showCloudBoxes(_:)), keyEquivalent: "")
            boxes.toolTip = "Every project's box: what runs on it, what it costs, and Stop"
            cloudItems += (cloudItems.isEmpty ? [.separator()] : []) + [boxes]
        }
        if !cloud.isReady {
            let setUp = NSMenuItem(title: "Set Up Cloud…", action: #selector(AccountsController.showCloud(_:)), keyEquivalent: "")
            setUp.target = AccountsController.shared
            setUp.toolTip = "Run agents on a cloud box instead of this Mac"
            cloudItems += (cloudItems.isEmpty ? [.separator()] : []) + [setUp]
        }
        cloudItems.forEach(menu.addItem)
    }

    private func projectCloudItems(_ root: String) -> [NSMenuItem] {
        let item = NSMenuItem(title: "Run New Agents in the Cloud", action: #selector(toggleCloud(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = root
        item.state = CloudSettings.isCloud(projectRoot: root) ? .on : .off
        item.isEnabled = !CloudSettings.forced
        item.toolTip = CloudSettings.forced
            ? "TAKO_CLOUD=1 runs every project in the cloud"
            : "Agents started from now on run on this project's cloud boxes; running agents stay where they are"
        let github = NSMenuItem(title: CloudSettings.githubTitle, action: #selector(toggleGitHub(_:)), keyEquivalent: "")
        github.target = self
        github.state = CloudSettings.sharesGitHub ? .on : .off
        github.toolTip = CloudSettings.githubWarning
        return [item, github] + CloudMenu.items(projectRoot: root) + carry.items(root: root)
    }

    @objc private func toggleGitHub(_ sender: NSMenuItem) {
        CloudSettings.sharesGitHub.toggle()
    }

    @objc private func toggleCloud(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        CloudSettings.setCloud(sender.state != .on, projectRoot: root)
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard let session = store.selected else { return }
        let actions = store.projectActions(for: session)
        guard actions.indices.contains(sender.tag) else { return }
        store.run(actions[sender.tag], for: session)
    }
}
