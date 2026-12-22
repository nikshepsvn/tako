import SwiftUI

/// After a restart: which agents the quit cut off, with the one action that continues them. Tako
/// never does it by itself, since the user may have quit to stop them.
struct InterruptedRow: View {
    let labels: [String]
    let resume: () -> Void
    let dismiss: () -> Void

    private var message: String {
        labels.count == 1 ? "@\(labels[0]) was in the middle of a turn when Tako closed."
            : "\(labels.count) agents were in the middle of a turn when Tako closed."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(message)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                Button(labels.count == 1 ? "Continue" : "Continue All", action: resume)
                Button("Not Now", action: dismiss)
            }
            .buttonStyle(.secondaryAction)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.attention.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .help(labels.map { "@" + $0 }.joined(separator: ", "))
    }
}
