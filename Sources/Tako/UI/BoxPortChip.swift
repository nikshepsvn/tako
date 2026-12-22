import AppKit
import SwiftUI

/// A port that listens on an agent's box and isn't open on this Mac. A click opens it here and
/// shows its page; from then on `PortChips` has it like any other.
struct BoxPortChip: View {
    let port: BoxPort

    var body: some View {
        Button { open { $0.openOutside() } } label: { Tag(text: port.label, mono: true) }
            .buttonStyle(.plain)
            .help(port.help)
            .contextMenu {
                Button("Open in Browser") { open { $0.openOutside() } }
                Button("Open in Tako") { open { PreviewWindowController.show(port: $0.port) } }
            }
    }

    private func open(_ show: @escaping @MainActor (DevServer) -> Void) {
        Task { @MainActor in
            guard let server = await port.open() else { return NSSound.beep() }
            show(server)
        }
    }
}
