import SwiftUI

/// Phone Mode came back on by itself after a restart: said in full above the agents, with the one
/// click that ends it, since the user may be at the Mac again.
struct PhoneModeReturnedRow: View {
    let since: Date
    let turnOff: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("Phone Mode is still on, as it was when Tako closed (since \(since.formatted(date: .omitted, time: .shortened))). Agents ask Sumi, not you.")
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            Button("Turn Off", action: turnOff).buttonStyle(.secondaryAction)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.attention.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }
}
