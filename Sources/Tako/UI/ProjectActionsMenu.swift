import AppKit

/// The sidebar footer's Run menu: the selected session's project actions (tests, dev server,
/// build), rebuilt each time it opens.
@MainActor
final class ProjectActionsMenu: NSObject, NSMenuDelegate {
    private let store: SessionStore
    private let menu = NSMenu(title: "Actions")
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
        // The key was looked up when the menu last opened; look again, and show the items in the
        // open menu if one has been added since.
        Task { @MainActor [weak self] in
            await CloudAvailability.shared.refresh()
            self?.addCloudItems()
        }
    }

    /// Where the project's new agents run (this Mac, or the project's cloud box), and what its box
    /// may use. Only with a boat key, or to switch back a project that is set to Cloud; added once
    /// per opening.
    private func addCloudItems() {
        guard !menu.items.contains(where: { $0.action == #selector(toggleCloud(_:)) }),
              let root = store.selected?.git?.mainRoot,
              CloudAvailability.shared.hasKey || CloudSettings.isCloud(projectRoot: root) else { return }
        menu.addItem(.separator())
        let item = NSMenuItem(title: "Run New Agents in the Cloud", action: #selector(toggleCloud(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = root
        item.state = CloudSettings.isCloud(projectRoot: root) ? .on : .off
        item.isEnabled = !CloudSettings.forced
        item.toolTip = CloudSettings.forced
            ? "TAKO_CLOUD=1 runs every project in the cloud"
            : "Agents started from now on run on this project's box; running agents stay where they are"
        menu.addItem(item)
        let github = NSMenuItem(title: CloudSettings.githubTitle, action: #selector(toggleGitHub(_:)), keyEquivalent: "")
        github.target = self
        github.state = CloudSettings.sharesGitHub ? .on : .off
        github.toolTip = "Sends this Mac's gh sign-in to every cloud box, to clone private repositories and push. Any code that runs on a box can use it"
        menu.addItem(github)
        carry.add(to: menu, root: root)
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
