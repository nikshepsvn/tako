import AppKit
import SwiftUI
import XCTest
@testable import Tako

/// The sidebar observes the whole store, so any store change re-runs its body. Rows must not
/// follow: each redraws for its own session, or when its selection or store-derived facts change.
@MainActor
final class SidebarRenderTests: XCTestCase {
    private func session(_ label: String) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        spec.baseBranch = "main"
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "render test", force: .idle)
        session.git = GitInfo(project: "atlas", branch: "feat/" + label, root: "/workspace/atlas", isWorktree: true, mainRoot: "/workspace/atlas")
        return session
    }

    private func settle(_ view: NSView) {
        for _ in 0..<8 {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testAStoreChangeOnlyRedrawsTheRowsItConcerns() throws {
        let sessions = ["one", "two", "three", "four", "five", "six"].map(session)
        defer { sessions.forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: sessions)
        let actions = SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in },
                                     close: { _ in }, review: { _ in })
        let host = NSHostingView(rootView: SidebarView(store: store, actions: actions).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: 336, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        settle(host)
        XCTAssertGreaterThanOrEqual(SidebarRenderCounter.agentRows, sessions.count, "every row drew once")

        // Something no row shows: the inspector's tab.
        SidebarRenderCounter.agentRows = 0
        store.inspectorTab = store.inspectorTab == .info ? .activity : .info
        settle(host)
        let unrelated = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after an unrelated store change: \(unrelated) of \(sessions.count)")
        XCTAssertEqual(unrelated, 0, "a store change no row reads redrew rows")

        // A new selection: the row losing it and the row gaining it.
        store.select(sessions[0])
        settle(host)
        SidebarRenderCounter.agentRows = 0
        store.select(sessions[3])
        settle(host)
        let selection = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after a selection change: \(selection) of \(sessions.count)")
        XCTAssertLessThanOrEqual(selection, 2 * 2, "a selection change redrew rows it doesn't concern")

        // One session's own change: only its row.
        SidebarRenderCounter.agentRows = 0
        sessions[5].agentStatus = "Reading the tests"
        settle(host)
        let own = SidebarRenderCounter.agentRows
        print("SidebarRenderTests: rows redrawn after one session changed: \(own) of \(sessions.count)")
        XCTAssertGreaterThanOrEqual(own, 1, "the changed row redrew")
        XCTAssertLessThanOrEqual(own, 2, "another session's change redrew unrelated rows")

        // What an agent is doing concerns neither the composer nor the footer; the layout and who
        // is waiting do.
        SidebarRenderCounter.chrome = 0
        sessions[5].summary = "Read the tests"
        store.objectWillChange.send()
        settle(host)
        XCTAssertEqual(SidebarRenderCounter.chrome, 0, "an agent's own news redrew the composer or the footer")
        let savedLayout = UserDefaults.standard.string(forKey: "layout")
        defer { UserDefaults.standard.set(savedLayout, forKey: "layout") }
        store.setLayout(store.layout == .grid ? .split : .grid)
        settle(host)
        XCTAssertGreaterThanOrEqual(SidebarRenderCounter.chrome, 1, "the layout picker follows the layout")
        SidebarRenderCounter.chrome = 0
        sessions[2].apply(.processStarted, source: "render test", force: .needsInput("a question"))
        store.objectWillChange.send()
        settle(host)
        XCTAssertGreaterThanOrEqual(SidebarRenderCounter.chrome, 1, "the footer says who is waiting")

        // A whole request laid out in one row leaves the others alone.
        SidebarRenderCounter.agentRows = 0
        let call = PendingToolCall(tool: "Bash", input: ["command": "make\nmake test"], cwd: nil, workspace: nil)
        sessions[4].pendingRequest = call.summary
        sessions[4].pendingCall = call
        settle(host)
        XCTAssertLessThanOrEqual(SidebarRenderCounter.agentRows, 2, "one session's request redrew unrelated rows")
    }
}
