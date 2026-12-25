import AppKit

/// Asks which of a project's env files may go to its cloud box: each by path, with how many
/// variables it sets and never a value.
@MainActor
enum EnvFileSheet {
    private static let width: CGFloat = 380, rowHeight: CGFloat = 22, visibleRows = 8

    /// The paths that were ticked, or nil when there is no window to ask in. Never app-modal: an
    /// agent that starts must not freeze Tako.
    static func ask(_ question: EnvQuestion) async -> Set<String>? {
        guard !Task.isCancelled, !TestHost.isActive, let window = window() else { return nil }
        let (alert, boxes) = make(question)
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        let sheet = alert.window
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    MainActor.assumeIsolated {
                        let picked = response == .alertFirstButtonReturn ? boxes.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue } : []
                        // In a review, closing it with Cancel changes nothing.
                        continuation.resume(returning: question.isReview && response != .alertFirstButtonReturn ? nil : Set(picked))
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in window.endSheet(sheet, returnCode: .cancel) }
        }
    }

    private static func window() -> NSWindow? {
        ([NSApp.mainWindow, NSApp.keyWindow] + NSApp.windows).compactMap { $0 }
            .first { $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain }
    }

    static func make(_ question: EnvQuestion) -> (alert: NSAlert, boxes: [NSButton]) {
        let alert = NSAlert()
        alert.messageText = question.isReview ? "Env files for \(question.project)'s cloud boxes"
            : "Send \(question.files.count == 1 ? "this env file" : "these env files") to \(question.project)'s cloud boxes?"
        alert.informativeText = "Git doesn't have them, so agents there start without. The ticked ones go to this project's boxes only, now and "
            + "whenever they change. Any code that runs on the box can read them. You can change this in the Run menu."
        if question.sessionOnly {
            alert.messageText = "Send env files with this session?"
            alert.informativeText = "Tako reads the selected files from the main checkout, keeps copies in memory on the box and removes those copies on close. Any code on the box can read or copy them. Your choice applies only to this session, including reconnects and retries on this box within 10 minutes. If you don't answer within 10 minutes, the move stops."
        }
        let boxes = question.files.map { file -> NSButton in
            let title = file.summary + (file.looksLikeProduction ? ", looks like production" : "")
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            box.identifier = NSUserInterfaceItemIdentifier(file.path)
            box.state = question.ticked.contains(file.path) ? .on : .off
            box.lineBreakMode = .byTruncatingMiddle
            box.toolTip = title
            return box
        }
        alert.accessoryView = list(boxes)
        let send = alert.addButton(withTitle: question.isReview ? "Save" : "Send Ticked Files")
        alert.addButton(withTitle: question.isReview ? "Cancel" : "Don't Send").keyEquivalent = "\u{1b}"
        // It opens a moment after the agent was started, when the user may be typing: Return must
        // not send anything.
        if !question.isReview { send.keyEquivalent = "" }
        return (alert, boxes)
    }

    private static func list(_ boxes: [NSButton]) -> NSView {
        let height = CGFloat(boxes.count) * rowHeight
        let rows = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        for (index, box) in boxes.enumerated() {
            box.frame = NSRect(x: 0, y: height - CGFloat(index + 1) * rowHeight, width: width, height: rowHeight)
            rows.addSubview(box)
        }
        guard boxes.count > visibleRows else { return rows }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(visibleRows) * rowHeight))
        scroll.documentView = rows
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        rows.scroll(NSPoint(x: 0, y: height))
        return scroll
    }
}

/// The Run menu's items for what goes along to a project's box.
@MainActor
final class CarryMenu: NSObject {
    func items(root: String) -> [NSMenuItem] {
        let env = NSMenuItem(title: CloudSettings.envTitle, action: #selector(chooseEnvFiles(_:)), keyEquivalent: "")
        env.target = self
        env.representedObject = root
        env.toolTip = "Which of this project's env files Tako sends to its boxes"
        let setup = NSMenuItem(title: CloudSettings.setupTitle, action: #selector(toggleSetup(_:)), keyEquivalent: "")
        setup.target = self
        setup.state = CloudSettings.sendsSetup ? .on : .off
        setup.toolTip = "Your own CLAUDE.md, AGENTS.md, skills, agents and commands, never settings, hooks or sign-ins. "
            + "Turned off, the next start takes them off the box again"
        return [env, setup]
    }

    @objc private func toggleSetup(_ sender: NSMenuItem) { CloudSettings.sendsSetup.toggle() }

    @objc private func chooseEnvFiles(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        Task { @MainActor in await Self.choose(root) }
    }

    /// The same question again, with the answers so far. What changes goes with the next start.
    static func choose(_ root: String) async {
        let name = (root as NSString).lastPathComponent, key = CloudProject(root: root, name: name).key
        guard let found = await Task.detached(operation: { EnvFiles.find(in: root) }).value else {
            return tell("Git couldn't list the env files of \(name)", "Check that \(abbreviateHome(root)) is still a git repository.")
        }
        guard !found.files.isEmpty else {
            return tell("\(name) has no env files to send", found.leftOut.isEmpty ? "Tako looks for files such as .env and .env.local that git doesn't track."
                : "These can't go: \(LeftOut.list(found.leftOut)).")
        }
        do {
            let choice = try CarryRecord.read(CloudSessions.directory).env[key]
            let ticked = choice?.send ?? Set(found.files.filter { !$0.looksLikeProduction }.map(\.path))
            guard let picked = await EnvFileSheet.ask(EnvQuestion(project: name, files: found.files, ticked: ticked, isReview: true)) else { return }
            var record = try CarryRecord.read(CloudSessions.directory)
            record.env[key] = (record.env[key] ?? EnvChoice()).answered(asked: found.files.map(\.path), picked: picked)
            try record.write(CloudSessions.directory)
        } catch {
            tell("The choice couldn't be saved", "Tako can't read or write \(CarryRecord.file) in its cloud folder: \(error.localizedDescription)")
        }
    }

    private static func tell(_ headline: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = headline
        alert.informativeText = detail
        presentAlert(alert, in: nil)
    }
}
