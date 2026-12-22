import SwiftUI

/// What an agent asks to do, over its Allow button: the first lines, then all of it on request.
/// Nothing is cut without saying so, and the lines the risk check flagged are marked.
struct RequestText: View {
    let request: RequestDetail
    @Binding var open: Bool

    /// What fits the card closed, at the sidebar's usual width.
    private static let rows = 6, columns = 34
    /// Opened past this many rows it scrolls, so the buttons stay in reach.
    private static let openRows = 18
    private static let openHeight: CGFloat = 260

    var body: some View {
        let preview = request.preview(rows: Self.rows, columns: Self.columns)
        VStack(alignment: .leading, spacing: Space.xs) {
            if let note = request.riskNote(open ? RequestDetail.Preview(lines: request.lines) : preview) {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(Typeface.caption.weight(.medium))
                    .foregroundStyle(Palette.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !open || preview.isWhole {
                VStack(alignment: .leading, spacing: 0) { rows(preview.lines) }
            } else if request.preview(rows: Self.openRows, columns: Self.columns).isWhole {
                VStack(alignment: .leading, spacing: 0) { rows(request.lines) }
            } else {
                ScrollView { LazyVStack(alignment: .leading, spacing: 0) { rows(request.lines) } }
                    .scrollIndicators(.visible)
                    .frame(height: Self.openHeight)
            }
            if !preview.isWhole {
                ShowMoreButton(title: open ? "Show less" : request.showAllTitle) { open.toggle() }
            }
        }
    }

    private func rows(_ lines: [String]) -> some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            let flagged = request.flagged.contains(index)
            Text(line.isEmpty ? " " : line)
                .font(Typeface.codeSmall)
                .foregroundStyle(flagged ? Palette.attention : Tone.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.attention.opacity(flagged ? 0.12 : 0))
        }
    }
}

/// The quiet line under cut text that opens the rest.
struct ShowMoreButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(Typeface.caption.weight(.medium))
            .foregroundStyle(Tone.muted)
            .underline()
    }
}
