import AppKit
import SwiftUI
import XCTest
@testable import Tako

/// Captures of the failure and first-run states for review, beside InterfaceSnapshotTests'
/// (same switch: TEST_RUNNER_TAKO_CAPTURE_UI). An expired approval, launches held back with
/// their reason, an inline error with Retry, and the first-run checklist.
@MainActor
final class FailureCaptureTests: XCTestCase {
    func testCaptureFailureStates() throws {
        guard let path = ProcessInfo.processInfo.environment["TAKO_CAPTURE_UI"], !path.isEmpty else {
            throw XCTSkip("Set TAKO_CAPTURE_UI to capture native interface previews.")
        }
        guard GhosttyRuntime.shared.app == nil else {
            throw XCTSkip("Visual fixtures require an inactive Ghostty runtime.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let waiting = sample("migrations", state: .needsInput("Bash: pnpm prisma migrate dev"))
        waiting.pendingRequest = "Bash: pnpm prisma migrate dev"
        waiting.expiredRequest = ExpiredRequest(summary: "Bash: pnpm prisma migrate dev", at: Date().addingTimeInterval(-60))
        let working = sample("api-contracts", state: .working)
        working.agentStatus = "Validating API contracts"
        defer { [waiting, working].forEach { $0.terminate() } }
        let store = SessionStore(previewSessions: [waiting, working])
        store.inspectorTab = .info
        try capture(SidebarView(store: store, actions: inertActions), size: NSSize(width: 336, height: 420),
                    name: "approval-expired-sidebar", output: output)
        try capture(InspectorView(store: store, actions: inertActions), size: NSSize(width: 360, height: 520),
                    name: "approval-expired-inspector", output: output)

        var draft = NewSessionDraft()
        draft.kind = .codex
        draft.cwd = "/workspace/atlas"
        try capture(NewSessionView(draft: draft, recentDirectories: ["/workspace/atlas"], defaultName: "alpha",
                                   onCreate: { _ in }, onCancel: {}, installedKinds: [.claude]),
                    size: NSSize(width: 584, height: 640), name: "new-terminal-not-installed", output: output)

        let empty = SessionStore(previewSessions: [])
        try capture(QuickAskView(store: empty, dismiss: {}, installedKinds: [.claude, .codex, .agy]),
                    size: NSSize(width: 640, height: 180), name: "quick-ask-no-folder", output: output)

        try capture(VStack(spacing: Space.m) {
            InlineErrorRow(message: "Couldn't restore the files: the checkpoint is gone.", retry: {})
            InlineErrorRow(message: "git push failed: the remote rejected the branch (non-fast-forward).", retry: {})
        }.padding(Space.m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top),
                    size: NSSize(width: 360, height: 150), name: "inline-error", output: output)
        // Quick Ask's floating material doesn't draw offscreen (quick-ask.png is blank too), so
        // its two block rows are captured on their own as well.
        try capture(VStack(spacing: Space.m) {
            LaunchBlockRow(block: .noFolderYet) {}
            LaunchBlockRow(block: .notInstalled(.agy)) {}
            LaunchBlockRow(block: .signedOut(.claude, account: "Work")) {}
        }.padding(Space.m).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top),
                    size: NSSize(width: 640, height: 220), name: "launch-blocked-rows", output: output)

        try capture(EmptyStateView(preview: .init(installed: [.codex], signedIn: [], agentStarted: false)),
                    size: NSSize(width: 1060, height: 900), name: "first-run-checklist", output: output)
        try capture(EmptyStateView(preview: .init(installed: [], signedIn: [], agentStarted: false)),
                    size: NSSize(width: 420, height: 900), name: "first-run-nothing-installed", output: output)
        try capture(EmptyStateView(preview: .init(installed: [.claude], signedIn: [.claude], agentStarted: true)),
                    size: NSSize(width: 1060, height: 760), name: "empty-after-first-run", output: output)
    }

    private var inertActions: SessionActions {
        SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in },
                       close: { _ in }, review: { _ in })
    }

    private func sample(_ label: String, state: AgentState) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/workspace/atlas")
        spec.baseBranch = "main"
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "visual fixture", force: state)
        session.git = GitInfo(project: "atlas", branch: "feat/\(label)", root: "/workspace/atlas", isWorktree: true, mainRoot: "/workspace/atlas")
        return session
    }

    private func capture<Content: View>(_ view: Content, size: NSSize, name: String, output: URL) throws {
        let host = NSHostingView(rootView: view.background(Tone.deep).environment(\.colorScheme, .dark))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Ink.deep
        window.contentView = host
        defer { window.close() }
        for _ in 0..<12 {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        image.size = size
        host.cacheDisplay(in: host.bounds, to: image)
        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
