import SwiftUI

struct NewSessionDraft {
    var kind: SessionKind = .claude
    var label = ""
    var cwd = NSHomeDirectory()
    var command = ""
    var worktree = false
    /// nil: the account picked for new agents of this kind.
    var account: String?
    /// Agents: permission mode, model and effort.
    var options = AgentOptions(mode: AppSettings.defaultMode)
    /// Agents: run this one in the cloud (true) or on this Mac (false). nil: as the project is set.
    var cloud: Bool?

    /// What the choice shows: the user's own, else the project's setting.
    func runsInCloud(project: Bool) -> Bool { cloud ?? project }

    /// The session to launch. The project's own setting is never changed by this choice.
    var spec: LaunchSpec {
        var spec = LaunchSpec(label: label, kind: kind, cwd: cwd, command: command)
        guard kind.isAgent else { return spec }
        if let account { spec.account = account }
        if !options.isEmpty { spec.options = options }
        spec.cloud = cloud
        return spec
    }
}

/// A sheet for starting anything: an agent, a shell, a server, a browser.
struct NewSessionView: View {
    @State var draft: NewSessionDraft
    let recentDirectories: [String]
    /// What an unnamed agent or shell will be called (alpha, bravo…).
    let defaultName: String
    let onCreate: (NewSessionDraft) -> Void
    let onCancel: () -> Void
    /// Opens a terminal that signs the account in.
    var onSignIn: (AgentAccount) -> Void = { _ in }
    /// Opens Settings › Cloud; the draft is what to come back to.
    var onSetUpCloud: (NewSessionDraft) -> Void = { _ in }
    /// Which agents are installed, for previews; nil asks the PATH.
    var installedKinds: Set<SessionKind>? = nil
    @ObservedObject private var installed = InstalledAgents.shared
    @ObservedObject private var cloud = CloudAvailability.shared
    /// The folder's project is set to Cloud.
    @State private var projectInCloud = false
    /// The accounts set for the folder's project.
    @State private var projectAccounts: [SessionKind: String] = [:]
    /// Why this Mac has no room for one more agent right now; nil when it has.
    @State private var shortOfRoom: String?
    @StateObject private var models = ModelPicker()
    @FocusState private var focus: Field?

    private enum Field { case label, command }

    private var canCreate: Bool {
        launchBlock?.preventsLaunch != true && !needsCloudSetup && !(draft.kind == .server && draft.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// The project or the user says Cloud, and it can't start a box. The agent isn't started on this
    /// Mac instead.
    private var needsCloudSetup: Bool {
        draft.kind.isAgent && draft.runsInCloud(project: projectInCloud) && cloud.isKnown && !cloud.isReady
    }

    /// The cloud is only offered, and only where it could start a box.
    private var offersCloud: Bool {
        draft.kind.isAgent && !draft.runsInCloud(project: projectInCloud) && cloud.isReady
    }

    /// The account the agent will start on: the one picked, else the one new agents use.
    private var account: AgentAccount? {
        AccountStore.shared.account(accountID, kind: draft.kind)
    }

    private var accountID: String {
        AccountStore.shared.startingID(chosen: draft.account, project: projectAccounts[draft.kind], kind: draft.kind)
    }

    private var launchBlock: LaunchBlock? {
        let account = self.account
        return LaunchBlock.check(kind: draft.kind,
                                 installed: installedKinds.map { $0.contains(draft.kind) } ?? installed.isInstalled(draft.kind),
                                 accountName: account?.name ?? "Default", isDefaultAccount: account?.isDefault ?? true,
                                 signedIn: account.map { AccountStore.signedInEmail($0) != nil } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("New Terminal").font(Typeface.title)

            HStack(spacing: Space.xs) {
                ForEach(SessionKind.allCases) { kind in
                    KindButton(kind: kind, selected: draft.kind == kind) {
                        draft.kind = kind
                        draft.account = nil
                        focus = kind == .server || kind == .browser ? .command : .label
                    }
                }
            }

            VStack(alignment: .leading, spacing: Space.m) {
                FieldRow(title: "Name") {
                    // A name, not code: the proportional face, like the sidebar shows it.
                    TextField("", text: $draft.label, prompt: Text(labelPlaceholder))
                        .textFieldStyle(.roundedBorder)
                        .font(Typeface.body)
                        .focused($focus, equals: .label)
                        .accessibilityLabel("Name")
                }
                FieldRow(title: "Folder") {
                    // A pop-up like Permissions below it (same chevron, same width), with
                    // "Choose Folder…" as its last item.
                    Picker("Folder", selection: folderChoice) {
                        ForEach(folderOptions, id: \.self) { dir in
                            Text(abbreviateHome(dir)).lineLimit(1).truncationMode(.head).tag(dir)
                        }
                        Divider()
                        Text("Choose Folder…").tag(Self.chooseFolderTag)
                    }
                    .labelsHidden()
                    .frame(width: Size.picker, alignment: .leading)
                    .help(draft.cwd)
                    .accessibilityLabel("Working folder")
                }
                if draft.kind.isAgent {
                    agentFields
                }
                FieldRow(title: commandTitle) {
                    TextField("", text: $draft.command, prompt: Text(commandPlaceholder))
                        .textFieldStyle(.roundedBorder)
                        .font(Typeface.code)
                        .focused($focus, equals: .command)
                        .accessibilityLabel(commandTitle)
                }
            }

            if needsCloudSetup {
                CloudRow(text: "This agent would run in the cloud, which isn't set up yet.", button: "Set Up Cloud…") { onSetUpCloud(draft) }
            } else if let launchBlock {
                LaunchBlockRow(block: launchBlock) { launchBlock.perform(signIn: onSignIn, account: account) }
            } else if let shortOfRoom, offersCloud {
                // Only where it runs changes: Create still starts it.
                CloudRow(text: "This Mac has little room for another agent: \(shortOfRoom). A cloud box has its own memory, and costs money while it runs.",
                         button: "Run in the Cloud Instead") { draft.cloud = true }
            } else {
                Text(hint)
                    .font(Typeface.callout)
                    .foregroundStyle(Tone.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: Space.s) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.secondaryAction)
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.primaryAction)
                    .disabled(!canCreate)
            }
        }
        .padding(Space.xl)
        .frame(width: 520)
        .foregroundStyle(Tone.text)
        .background(Tone.deep)
        .tint(Palette.accent)
        .onAppear {
            focus = draft.kind == .server || draft.kind == .browser ? .command : .label
            if installedKinds == nil { installed.refresh() }
        }
        .task { await cloud.refresh() }
        .task {
            // Snapshots say what is installed, and must not depend on this Mac's memory.
            while installedKinds == nil, !Task.isCancelled {
                shortOfRoom = Steward.shared.launchBlocker()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .task(id: modelPlace) { await models.load(modelPlace) }
        .task(id: draft.cwd) {
            let folder = draft.cwd
            let set = await Task.detached { CloudSettings.isCloud(folder: folder) }.value
            let accounts = await Task.detached { ProjectAccounts.accounts(folder: folder) }.value
            if !Task.isCancelled { projectInCloud = set; projectAccounts = accounts }
        }
    }

    private var modelPlace: ModelPicker.Place {
        ModelPicker.Place(folder: draft.cwd, kinds: [draft.kind], accounts: draft.account.map { [draft.kind: $0] } ?? [:], cloud: draft.cloud)
    }

    /// Each CLI keeps its own choice, so a model picked for one never reaches another.
    private func create() {
        var draft = draft
        if draft.kind.isAgent {
            let choice = models.choice(draft.kind)
            (draft.options.model, draft.options.effort) = (choice.model, choice.effort)
            models.used(for: [draft.kind], in: draft.cwd)
        }
        onCreate(draft)
    }

    @ViewBuilder private var agentFields: some View {
        if AccountStore.shared.accounts(for: draft.kind).count > 1 {
            FieldRow(title: "Account") {
                Picker("Account", selection: Binding(
                    get: { accountID },
                    set: { draft.account = $0 })) {
                    ForEach(AccountStore.shared.accounts(for: draft.kind)) { account in
                        Text(account.name + (AccountStore.signedInEmail(account).map { " · \($0)" } ?? " · not signed in"))
                            .tag(account.id)
                    }
                }
                .labelsHidden()
                .frame(width: Size.picker, alignment: .leading)
                .help(draft.account == nil && projectAccounts[draft.kind] == accountID ? "This project's account" : "The account this agent runs on")
                .accessibilityLabel("Account")
            }
        }
        FieldRow(title: "Runs On") {
            Picker("Runs On", selection: placeChoice) {
                Text("This Mac").tag(PlaceChoice.mac)
                // Without setup it can only be there because the project is set to it.
                if cloud.isReady || draft.runsInCloud(project: projectInCloud) { Text("Cloud").tag(PlaceChoice.cloud) }
                if cloud.isKnown, !cloud.isReady {
                    Divider()
                    Text("Set Up Cloud…").tag(PlaceChoice.setUp)
                }
            }
            .labelsHidden()
            .frame(width: Size.picker, alignment: .leading)
            .help("Where this agent runs. The project's own setting is in the Run menu.")
            .accessibilityLabel("Runs on")
        }
        FieldRow(title: "Permissions") {
            Picker("Permissions", selection: $draft.options.mode) {
                Text("Use the agent's own").tag(PermissionMode?.none)
                Divider()
                ForEach(PermissionMode.allCases) { Text($0.title).tag(PermissionMode?.some($0)) }
            }
            .labelsHidden()
            .frame(width: Size.picker, alignment: .leading)
            .help(draft.options.mode?.detail ?? "Use the agent's own permission settings")
            .accessibilityLabel("Permissions")
        }
        FieldRow(title: "Model") {
            ModelField(picker: models, kind: draft.kind)
                .frame(width: Size.picker, alignment: .leading)
        }
        FieldRow(title: "") {
            Toggle("Work in its own worktree, on its own branch", isOn: $draft.worktree)
                .toggleStyle(.checkbox)
                .font(Typeface.callout)
        }
    }

    private enum PlaceChoice { case mac, cloud, setUp }

    private var placeChoice: Binding<PlaceChoice> {
        Binding(get: { draft.runsInCloud(project: projectInCloud) ? .cloud : .mac }, set: { choice in
            switch choice {
            case .mac: draft.cloud = false
            case .cloud: draft.cloud = true
            case .setUp: onSetUpCloud(draft)
            }
        })
    }

    private static let chooseFolderTag = "\u{0}choose"

    /// The recent folders, with the current one first if it isn't among them.
    private var folderOptions: [String] {
        recentDirectories.contains(draft.cwd) ? recentDirectories : [draft.cwd] + recentDirectories
    }

    private var folderChoice: Binding<String> {
        Binding(get: { draft.cwd }, set: { choice in
            if choice == Self.chooseFolderTag { chooseFolder() } else { draft.cwd = choice }
        })
    }

    private var labelPlaceholder: String {
        let folder = URL(fileURLWithPath: expandTilde(draft.cwd)).lastPathComponent.lowercased()
        switch draft.kind {
        case .server: return "\(folder)-server"
        default: return defaultName
        }
    }

    private var commandTitle: String {
        switch draft.kind {
        case .kumo, .claude, .codex, .agy: return "Arguments"
        case .server: return "Command"
        case .shell: return "Run"
        case .browser: return "Address"
        }
    }

    private var commandPlaceholder: String {
        switch draft.kind {
        case .kumo, .claude, .codex, .agy, .shell: return "Optional"
        case .server: return "pnpm dev"
        case .browser: return "localhost:3000"
        }
    }

    private var hint: String {
        let label = draft.label.isEmpty ? labelPlaceholder : normalizeLabel(draft.label)
        switch draft.kind {
        case .kumo: return "Runs Kumo as \(label), unifying Astra, Neon & Claude under one shared SQLite Brain and warm session pool."
        case .claude: return "Runs Claude Code as \(label). Other agents can message it by that name."
        case .codex: return "Runs Codex as \(label). Agents reach it through Tako's tools."
        case .agy: return "Runs Antigravity (agy) as \(label). Agents reach it through Tako's tools."
        case .server: return "Runs the command as \(label). Its ports show in the sidebar; agents can read its logs and restart it."
        case .shell: return "A login shell named \(label)."
        case .browser: return "A Chromium browser named \(label) that agents can drive. It shares logins with your other Tako browsers."
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Working Folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: expandTilde(draft.cwd))
        if panel.runModal() == .OK, let url = panel.url { draft.cwd = url.path }
    }
}

/// What stands between this agent and the place it would run, with the button that changes that.
private struct CloudRow: View {
    let text: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(Typeface.caption)
                .foregroundStyle(Palette.attention)
                .accessibilityHidden(true)
            Text(text)
                .font(Typeface.callout)
                .foregroundStyle(Tone.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Space.xs)
            Button(button, action: action).buttonStyle(.secondaryAction)
        }
        .padding(Space.s)
        .background(Palette.attention.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }
}

private struct KindButton: View {
    let kind: SessionKind
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: Space.xs) {
                KindMark(kind: kind, font: Typeface.headline)
                    .foregroundStyle(selected ? kind.tint : Tone.muted)
                    .frame(height: Space.l + Space.xs)
                Text(kind.displayName)
                    .font(Typeface.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Tone.text : Tone.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Space.s)
            .background(selected ? Tone.raised : hovering ? Tone.surface : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(kind.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct FieldRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.m) {
            Text(title)
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .frame(width: 84, alignment: .trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
