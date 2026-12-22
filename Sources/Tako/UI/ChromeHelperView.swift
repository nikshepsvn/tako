import SwiftUI

/// On a box agent's card while it can use the user's Chrome, with the click that stops it; on the
/// helper's card, whose helper it is.
struct ChromeHelperStrip: View {
    let session: TerminalSession
    @ObservedObject var helpers: ChromeHelpers

    var body: some View {
        if helpers.isOn(session.id) {
            HStack(spacing: Space.xs) {
                Tag(text: "Uses your Chrome", tint: Palette.attention)
                    .help("Its box can ask for anything on the sites you're signed in to. It isn't limited to certain sites.")
                Button("Stop") { helpers.stop(session.id, why: "you stopped it") }
                    .buttonStyle(.secondaryAction)
                    .help("Close its Chrome helper now")
            }
        } else if let owner = session.spec.chromeHelperFor {
            let label = session.store?.sessions.first { $0.id == owner }?.label
            Tag(text: label.map { "Chrome helper for @\($0)" } ?? "Chrome helper", tint: Palette.attention)
                .help("Works in your own Chrome for an agent on a cloud box. Only you can answer its requests.")
        }
    }
}

/// The box agent's menu item that turns it on or off.
struct ChromeHelperMenuItem: View {
    let session: TerminalSession
    @ObservedObject var helpers: ChromeHelpers

    var body: some View {
        if helpers.isOn(session.id) {
            Button("Stop Using My Chrome") { helpers.stop(session.id, why: "you stopped it") }
        } else if helpers.isAllowed() {
            Button("Let It Use My Chrome…") { helpers.turnOnClicked(session) }
        } else {
            Button("Let It Use My Chrome (Off in Settings)") {}.disabled(true)
        }
    }
}

/// A helper's own menu: it can't be forked, slept, moved or handed on.
struct ChromeHelperMenu: View {
    let session: TerminalSession

    var body: some View {
        Button(session.isMinimized ? "Restore Tile" : "Minimize Tile") {
            session.store?.setMinimized(session, !session.isMinimized)
        }
        Divider()
        Button("Stop and Close", role: .destructive) { session.store?.close(session) }
    }
}
