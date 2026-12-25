import AppKit
import SwiftUI

/// Every cloud box this Mac made: what runs on it, what it cost today, what only it holds, and Stop.
struct BoxListView: View {
    /// Rows given up front (snapshots); otherwise read when the list opens.
    var preview: [BoxRow]? = nil
    let onDone: () -> Void
    @State private var rows: [BoxRow] = []
    @State private var loading = true
    @State private var busy: Set<String> = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Text("Cloud Boxes").font(Typeface.title)
            Text("Boat keeps a stopped disk free for at least \(BoxManager.diskKeptDays) days. Tako checks saved agent sign-ins before stopping. Older snapshots may still contain credentials. Costs are estimates.")
                .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            } else if rows.isEmpty {
                ContentUnavailableView("No Cloud Boxes", systemImage: "cloud",
                                       description: Text("A project gets one when its first cloud agent starts.")).frame(minHeight: 140)
            } else {
                table
                if let row = rows.first(where: { if case .stopped = $0.state { return $0.credentialsCleared == false }; return false }) {
                    Text("Couldn’t verify sign-out for \(row.project). The box stopped to limit costs. Review access before reusing it.")
                        .font(Typeface.callout).foregroundStyle(Palette.attention).fixedSize(horizontal: false, vertical: true)
                }
                if let warning = rows.compactMap({ $0.recoveryWarning(at: Date()) }).first {
                    Text(warning).font(Typeface.callout).foregroundStyle(Palette.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let message { Text(message).font(Typeface.caption).foregroundStyle(Palette.failed).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Done", action: onDone).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.xl)
        .frame(width: 760)
        .task {
            if let preview { (rows, loading) = (preview, false); return }
            // Only Tako's own memory is read, so this costs nothing while the list is open.
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private var table: some View {
        Table(rows) {
            TableColumn("Project") { row in
                Text(row.project).lineLimit(1).truncationMode(.middle).help(row.boxID)
            }
            .width(min: 110, ideal: 150)
            TableColumn("State") { row in
                VStack(alignment: .leading, spacing: 2) {
                    Tag(text: row.stateText, tint: row.state == .running ? Palette.running : Tone.muted).help(Self.since(row))
                    if case .stopped = row.state, row.id != GoldenBox.project.key {
                        Text(row.credentialsCleared == true ? "Logins cleared" : "Unverified")
                            .font(Typeface.callout).foregroundStyle(row.credentialsCleared == true ? Tone.muted : Palette.attention)
                            .help("Checks managed login files at shutdown. Earlier snapshots and conversations may remain.")
                    }
                }
            }
            .width(min: 100, ideal: 115)
            TableColumn("Agents") { row in
                Text(row.agents.isEmpty ? "None" : "\(row.agents.count)").foregroundStyle(row.agents.isEmpty ? Tone.muted : Tone.text)
                    .help(row.agents.map { "@" + $0 }.joined(separator: ", "))
            }
            .width(56)
            TableColumn("Today") { Text(CloudSettings.dollars($0.dollarsToday)).font(Typeface.body.monospacedDigit()) }
                .width(60)
            TableColumn("Not pushed") { row in
                let warning = row.recoveryWarning(at: Date())
                Text((warning == nil ? "" : "⚠︎ ") + row.workText)
                    .foregroundStyle(row.isAtRisk ? Palette.attention : Tone.muted)
                    .lineLimit(2).help(warning ?? row.workText)
            }
            .width(min: 130, ideal: 170)
            TableColumn("Action") { action($0) }
                .width(90)
        }
        .alternatingRowBackgrounds(.disabled)
        .frame(minHeight: 200)
    }

    @ViewBuilder private func action(_ row: BoxRow) -> some View {
        if row.state == .running {
            Button("Stop") { askToStop(row) }
                .buttonStyle(.secondaryAction).disabled(busy.contains(row.id))
                .accessibilityLabel("Stop the box of \(row.project)")
        } else {
            Button("Delete…") { askToDelete(row) }
                .buttonStyle(.destructiveAction).disabled(!row.mayDelete || busy.contains(row.id))
                .help(row.mayDelete ? "Deletes the box and its files" : "Close its agents first: their work is on this box.")
                .accessibilityLabel("Delete the box of \(row.project)")
        }
    }

    private static func since(_ row: BoxRow) -> String {
        guard case .stopped(let date?) = row.state else { return row.boxID }
        return "Stopped \(elapsed(since: date)) ago"
    }

    private func reload() async {
        let sessions = CloudSessions.shared
        let records = await sessions.boxes.allRecords, running = await sessions.boxes.running, ledger = await sessions.boxes.ledger
        let names = await Task.detached { BoxNames.all() }.value
        let agents = Dictionary(uniqueKeysWithValues: records.keys.map { ($0, sessions.agents(in: $0).map(\.label)) })
        rows = BoxRow.rows(records: records, running: running, ledger: ledger, names: names, agents: agents, now: Date())
        loading = false
    }

    private func askToStop(_ row: BoxRow) {
        let working = CloudSessions.shared.agents(in: row.id).filter { $0.state == .working }.count
        // Nothing is interrupted, and Return in a pane brings it back.
        guard working > 0 else { return perform(row) { try await CloudSessions.shared.stopBox(row.id) } }
        ask("Stop the box of \(row.project)?",
            "\(working) agent\(working == 1 ? " is" : "s are") working on it and will be interrupted. Its files are kept.", button: "Stop") {
            perform(row) { try await CloudSessions.shared.stopBox(row.id) }
        }
    }

    private func askToDelete(_ row: BoxRow) {
        ask("Delete the box of \(row.project)?", row.loss.sentence(now: Date()) + " This can't be undone.",
            button: row.loss.isSerious ? "Delete Anyway" : "Delete") {
            perform(row) { try await CloudSessions.shared.boxes.delete(key: row.id, accepting: row.loss) }
        }
    }

    private func ask(_ title: String, _ text: String, button: String, then act: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        // Return must not be the button that loses something.
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: button).hasDestructiveAction = true
        presentAlert(alert, in: nil) { if $0 == .alertSecondButtonReturn { act() } }
    }

    private func perform(_ row: BoxRow, _ work: @escaping @MainActor () async throws -> Void) {
        busy.insert(row.id)
        message = nil
        Task { @MainActor in
            do { try await work() } catch { message = "\(row.project): \(error)" }
            busy.remove(row.id)
            await reload()
        }
    }
}
