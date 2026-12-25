import SwiftUI

/// ⌃⌥Space from anywhere: type a task, press Return, and an agent starts on it in its own
/// worktree while you stay in whatever you were doing.
struct QuickAskView: View {
    @ObservedObject var store: SessionStore
    let dismiss: () -> Void
    @AppStorage("quickAskKind") private var kindName = SessionKind.claude.rawValue
    @AppStorage("quickAskFolder") private var savedFolder = ""
    /// Which agents are installed, for previews; nil asks the PATH.
    var installedKinds: Set<SessionKind>? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @State private var text = ""
    @FocusState private var focused: Bool

    /// The saved folder, if it still exists, or the newest one a terminal works in.
    private var knownFolder: String? {
        if !savedFolder.isEmpty, FileManager.default.fileExists(atPath: expandTilde(savedFolder)) { return savedFolder }
        return folders.first
    }

    private var launchBlock: LaunchBlock? {
        LaunchBlock.quickAsk(kind: kind, installed: installedKinds.map { $0.contains(kind) } ?? installed.isInstalled(kind),
                             hasFolder: knownFolder != nil)
    }

    private var kind: SessionKind { SessionKind(rawValue: kindName).flatMap { $0.isAgent ? $0 : nil } ?? .claude }

    private var folders: [String] {
        let roots = store.sessions.reversed().map { $0.git.map(GitInfo.mainRoot) ?? $0.spec.cwd }
        return Array(NSOrderedSet(array: roots).array as? [String] ?? [])
    }

    private var folder: String { knownFolder ?? NSHomeDirectory() }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.m) {
                WaveMark().frame(width: 22, height: 22)
                TextField("Ask a new agent…", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typeface.title.weight(.regular))
                    .lineLimit(1...6)
                    .focused($focused)
                    .onSubmit(submit)
                    .acceptsAttachments($text)
            }
            HStack(spacing: Space.s) {
                SegmentedTabs(options: [
                    (SessionKind.kumo.rawValue, "Kumo"),
                    (SessionKind.claude.rawValue, "Claude"),
                    (SessionKind.codex.rawValue, "Codex"),
                    (SessionKind.agy.rawValue, "AGY"),
                ],
                              selection: $kindName)
                    .fixedSize()
                Menu {
                    // Recent folders only: an open panel would take focus and close Quick Ask.
                    if folders.isEmpty { Text("Start an agent in Tako first") }
                    ForEach(folders, id: \.self) { dir in Button(abbreviateHome(dir)) { savedFolder = dir } }
                } label: {
                    Label(URL(fileURLWithPath: expandTilde(folder)).lastPathComponent, systemImage: "folder")
                }
                .menuStyle(.borderlessButton)
                .tint(Tone.muted)
                .fixedSize()
                .help(abbreviateHome(folder))
                Spacer()
                HStack(spacing: Space.xs) { KeyboardHint(keys: "↵"); Text("Start") }
                    .opacity(launchBlock == nil ? 1 : 0.4)
                    .accessibilityLabel(launchBlock == nil ? "Return starts the agent" : "Start is unavailable")
                HStack(spacing: Space.xs) { KeyboardHint(keys: "esc"); Text("Close") }
            }
            .font(Typeface.caption)
            .foregroundStyle(Tone.muted)
            if let launchBlock {
                LaunchBlockRow(block: launchBlock) { launchBlock.perform(newAgent: newAgent) }
            }
        }
        .padding(Space.l)
        .frame(width: 640)
        .foregroundStyle(Tone.text)
        .floatingSurface(fallback: Tone.deep)
        .onAppear {
            focused = true
            if installedKinds == nil { installed.refresh() }
        }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private func submit() {
        let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, launchBlock == nil else { return }
        // Settings ▸ "New agents start with" covers agents started from here too.
        let options = AppSettings.defaultMode.map { AgentOptions(mode: $0) }
        let (store, kind, folder) = (self.store, self.kind, self.folder)
        Task { @MainActor in
            let models = await Task.detached { ModelMemory.choices(folder: folder) }.value
            store.dispatch(task, kinds: [kind], cwd: folder, options: options, models: models)
        }
        text = ""
        dismiss()
    }

    /// Brings Tako forward with the New Terminal sheet, to pick the first agent's folder.
    private func newAgent() {
        dismiss()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.sendAction(#selector(AppDelegate.newSession(_:)), to: nil, from: nil)
    }
}
