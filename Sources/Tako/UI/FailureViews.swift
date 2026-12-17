import AppKit
import SwiftUI

/// A failure shown where it happened: what went wrong, in the failure color, with Retry when
/// trying again can help. One row for every inline error, so they all read alike.
struct InlineErrorRow: View {
    let message: String
    var retry: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.failed)
                .accessibilityHidden(true)
            Text(message)
                .font(Typeface.caption)
                .foregroundStyle(Tone.text)
                .textSelection(.enabled)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            if let retry {
                Button("Retry", action: retry).buttonStyle(PanelButtonStyle())
            }
        }
        .padding(Space.s)
        .background(Palette.failed.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Error: \(message)")
    }
}

/// A request Tako held until it ran out of time. The agent's own prompt still waits in its
/// terminal, so that is where it can be answered.
struct ExpiredRequestNote: View {
    let expired: ExpiredRequest
    /// The sidebar's card has Allow and Deny right under it; the inspector spells it out.
    var compact = false
    let showTerminal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Tag(text: "Expired", tint: Palette.attention)
                Text(compact ? "Answer below or in its terminal." : expired.summary)
                    .font(compact ? Typeface.caption : Typeface.codeSmall)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !compact {
                Text("No one answered for 9 minutes, so Tako stopped holding this request. The agent's own prompt is still waiting in its terminal.")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Answer in Terminal", action: showTerminal)
                    .buttonStyle(PanelButtonStyle())
                    .padding(.top, Space.xxs)
            }
        }
        .help("Expired \(expired.at.formatted(date: .omitted, time: .shortened)): \(expired.summary)")
    }
}

/// Why the chosen agent can't start, with the fix beside it.
struct LaunchBlockRow: View {
    let block: LaunchBlock
    let fix: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.attention)
                .accessibilityHidden(true)
            Text(block.reason)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            Button(block.actionTitle, action: fix).buttonStyle(PanelButtonStyle())
        }
        .padding(Space.s)
        .background(Palette.attention.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }
}

extension LaunchBlock {
    /// Runs the fix: the install page in the browser, the account's sign-in in a terminal, or
    /// the New Terminal sheet.
    @MainActor func perform(signIn: (AgentAccount) -> Void = { _ in }, account: AgentAccount? = nil, newAgent: () -> Void = {}) {
        switch self {
        case .noFolderYet:
            newAgent()
        case .notInstalled(let kind):
            if let page = kind.installPage { NSWorkspace.shared.open(page) }
        case .signedOut:
            if let account { signIn(account) }
        }
    }
}
