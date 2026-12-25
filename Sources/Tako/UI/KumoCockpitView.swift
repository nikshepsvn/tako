import SwiftUI

// MARK: - Stage 2: Native Kumo Brain, Roster & 4-Pool Perishable Quota Inspector Section

/// Shared Brain & 4-Pool Quota HUD shown in the Inspector's Info & Brain views.
/// Strictly uses Design.swift tokens (zero raw font/color/radius literals).
struct KumoBrainSection: View {
    let folder: String
    @ObservedObject var daemon: KumoDaemonClient
    @State private var newKind = "claim"
    @State private var newSubject = ""
    @State private var newContent = ""
    @State private var showComposer = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            quotaSection
            rosterSection
            claimsSection
            deadEndsSection
            quickActions
        }
        .onAppear { daemon.attach(to: folder) }
        .onChange(of: folder) { _, next in daemon.attach(to: next) }
    }

    private var quotaSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("4-Pool Quotas") {
                HStack(spacing: Space.xs) {
                    if daemon.connected {
                        Tag(text: "live", tint: Palette.running)
                    }
                    IconButton(symbol: "arrow.clockwise", help: "Refresh 4-pool quotas") {
                        daemon.refreshQuotas()
                    }
                }
            }
            if daemon.quotas.isEmpty {
                Text(daemon.binaryMissing ? "kumo binary not found on PATH (~/.local/bin/kumo)." : "Probing Neon, AGY 3p, Astra & Claude pools…")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
            } else {
                ForEach(daemon.quotas) { pool in
                    HStack(spacing: Space.s) {
                        Text(pool.displayName)
                            .font(Typeface.callout)
                            .foregroundStyle(Tone.muted)
                            .frame(width: 58, alignment: .leading)
                        if let rem = pool.primaryRemaining {
                            Meter(fraction: 1.0 - rem, warning: 0.80)
                            Text("\(Int((rem * 100).rounded()))%")
                                .font(Typeface.caption.monospacedDigit())
                                .foregroundStyle(rem < 0.20 ? Palette.failed : rem < 0.45 ? Palette.attention : Palette.running)
                                .frame(width: 36, alignment: .trailing)
                        } else {
                            Spacer(minLength: 0)
                            Tag(text: "live", tint: Palette.running)
                        }
                    }
                }
            }
        }
    }

    private var rosterSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Swarm Roster") {
                Text(String(daemon.agents.count)).monospacedDigit()
            }
            if daemon.agents.isEmpty {
                Text("No Kumo swarm agents in this repo yet.")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
            } else {
                ForEach(daemon.agents.prefix(8)) { agent in
                    HStack(spacing: Space.s) {
                        Circle()
                            .fill(agent.state == "working" || agent.state == "starting" ? Palette.working
                                  : agent.state == "failed" ? Palette.failed : Palette.running)
                            .frame(width: Size.statusDot, height: Size.statusDot)
                        Text(agent.shortName)
                            .font(Typeface.callout.weight(.medium))
                            .foregroundStyle(Tone.text)
                            .lineLimit(1)
                        Text(agent.engine)
                            .font(Typeface.caption)
                            .foregroundStyle(Tone.faint)
                        Spacer(minLength: Space.xs)
                        if let pct = agent.cachePercent {
                            Tag(text: "\(pct)% cache", tint: pct >= 70 ? Palette.running : Tone.muted, mono: true)
                        }
                    }
                }
            }
        }
    }

    private var claimsSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Active Claims") {
                HStack(spacing: Space.xs) {
                    Text(String(daemon.claims.count)).monospacedDigit()
                    IconButton(symbol: showComposer ? "minus" : "plus", help: "Commit claim or dead end to shared Brain") {
                        showComposer.toggle()
                    }
                }
            }
            if showComposer {
                VStack(alignment: .leading, spacing: Space.xs) {
                    SegmentedTabs(options: [("claim", "Claim"), ("dead_end", "Dead End")], selection: $newKind)
                    if newKind == "claim" {
                        TextField("Subject key (e.g. auth.token_ttl)", text: $newSubject)
                            .textFieldStyle(.roundedBorder)
                            .font(Typeface.codeSmall)
                    }
                    TextField(newKind == "claim" ? "Verified fact or decision…" : "Ruled-out hypothesis…", text: $newContent)
                        .textFieldStyle(.roundedBorder)
                        .font(Typeface.callout)
                    HStack {
                        Spacer()
                        Button("Cancel") { showComposer = false }.buttonStyle(.secondaryAction)
                        Button("Commit") {
                            daemon.commitBrain(kind: newKind, subject: newSubject, content: newContent)
                            newSubject = ""
                            newContent = ""
                            showComposer = false
                        }
                        .buttonStyle(.primaryAction)
                        .disabled(newContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(Space.s)
                .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            }
            if daemon.claims.isEmpty {
                Text("No active claims yet. Agents commit verified findings here via Kumo MCP.")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
            } else {
                ForEach(daemon.claims.prefix(8)) { claim in
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        HStack(spacing: Space.xs) {
                            Tag(text: claim.subjectKey.isEmpty ? claim.id : claim.subjectKey, tint: Palette.kumo, mono: true)
                            Spacer(minLength: Space.xs)
                            Text("v\(claim.version)")
                                .font(Typeface.micro.monospacedDigit())
                                .foregroundStyle(Tone.faint)
                        }
                        Text(claim.content)
                            .font(Typeface.callout)
                            .foregroundStyle(Tone.text)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    .padding(Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                }
            }
        }
    }

    private var deadEndsSection: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Dead Ends") {
                Text(String(daemon.deadEnds.count)).monospacedDigit()
            }
            if daemon.deadEnds.isEmpty {
                Text("None ruled out yet.")
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.faint)
            } else {
                ForEach(daemon.deadEnds.prefix(6)) { dead in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        Image(systemName: "xmark.circle")
                            .font(Typeface.caption)
                            .foregroundStyle(Palette.failed)
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            Text(dead.hypothesis).font(Typeface.callout).foregroundStyle(Tone.text).lineLimit(2)
                            Text(dead.failureMode).font(Typeface.caption).foregroundStyle(Tone.faint).lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private var quickActions: some View {
        VStack(spacing: 0) {
            ActionRow(symbol: "checkmark.shield", title: "Run 3-Vendor Audit (git-diff)") {
                daemon.runAudit(target: "git-diff")
            }
            ActionRow(symbol: "arrow.counterclockwise", title: "Clean Context Restart (BLAKE3 Capsule)") {
                daemon.restartCleanContext()
            }
        }
        .padding(.horizontal, -Space.s)
    }
}

// MARK: - Stage 3: Native SwiftUI Kumo Cockpit (Backed by Live `kumo serve` Daemon)

struct KumoCockpitView: View {
    let folder: String
    @ObservedObject var daemon: KumoDaemonClient
    let onOpenTerminalTile: () -> Void
    @State private var draft = ""
    @State private var expandThinking = false

    private static let modelChoices: [(id: String, title: String)] = [
        ("auto", "Auto · 4-Pool"),
        ("astra", "Astra · xhigh"),
        ("neon", "Neon · xhigh"),
        ("helium", "Helium · fast"),
        ("fable", "Fable · Opus"),
        ("sonnet", "Sonnet"),
        ("3p-opus", "AGY 3p Opus"),
    ]

    private static let effortChoices = ["low", "medium", "high", "xhigh"]

    var body: some View {
        VStack(spacing: 0) {
            topStrip
            Hairline()
            streamArea
            Hairline()
            composerArea
        }
        .onAppear { daemon.attach(to: folder) }
        .onChange(of: folder) { _, next in daemon.attach(to: next) }
    }

    private var topStrip: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                Circle()
                    .fill(daemon.connected ? Palette.running : Palette.attention)
                    .frame(width: Size.statusDot, height: Size.statusDot)
                Text("Kumo")
                    .font(Typeface.headline)
                    .foregroundStyle(Palette.kumo)
                if !daemon.warmEngines.isEmpty {
                    Tag(text: "warm: " + daemon.warmEngines.joined(separator: "·"), tint: Palette.running, mono: true)
                }
                Spacer(minLength: Space.xs)
                IconButton(symbol: expandThinking ? "brain.head.profile.fill" : "brain.head.profile",
                           help: expandThinking ? "Hide reasoning traces" : "Show reasoning traces") {
                    expandThinking.toggle()
                }
                IconButton(symbol: "terminal", help: "Open full Kumo TUI tile (⇧⌘K)", action: onOpenTerminalTile)
            }
            if !daemon.quotas.isEmpty {
                HStack(spacing: Space.s) {
                    ForEach(daemon.quotas) { pool in
                        HStack(spacing: Space.xxs) {
                            Text(pool.displayName).font(Typeface.micro).foregroundStyle(Tone.faint)
                            if let rem = pool.primaryRemaining {
                                Text("\(Int((rem * 100).rounded()))%")
                                    .font(Typeface.micro.monospacedDigit())
                                    .foregroundStyle(rem < 0.20 ? Palette.failed : rem < 0.45 ? Palette.attention : Palette.running)
                            } else {
                                Text("●").font(Typeface.micro).foregroundStyle(Palette.running)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }

    private var streamArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.m) {
                    if daemon.entries.isEmpty && daemon.inflight == nil {
                        welcomeCard
                    }
                    ForEach(daemon.entries) { entry in
                        entryView(entry).id(entry.id)
                    }
                    if let cur = daemon.inflight {
                        inflightCard(cur).id("inflight")
                    }
                }
                .padding(Space.m)
            }
            .onChange(of: daemon.entries.count) { _, _ in
                if let last = daemon.entries.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
            .onChange(of: daemon.inflight?.text.count ?? 0) { _, _ in
                proxy.scrollTo("inflight", anchor: .bottom)
            }
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text("One warm web across Astra, Neon & Claude")
                .font(Typeface.headline)
                .foregroundStyle(Tone.text)
            Text("Switch models mid-thread with automatic BLAKE3 capsule handoffs, or launch a live cross-vendor swarm backed by this repo's shared SQLite Brain.")
                .font(Typeface.callout)
                .foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                Button("Audit git-diff") { daemon.runAudit(target: "git-diff") }
                    .buttonStyle(.secondaryAction)
                Button("Open TUI Tile", action: onOpenTerminalTile)
                    .buttonStyle(.secondaryAction)
            }
        }
        .padding(Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    @ViewBuilder
    private func entryView(_ entry: KumoChatEntry) -> some View {
        switch entry {
        case .user(_, let route, let text):
            VStack(alignment: .leading, spacing: Space.xxs) {
                Tag(text: route, tint: Palette.lilac, mono: true)
                Text(text)
                    .font(Typeface.body.weight(.medium))
                    .foregroundStyle(Tone.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Tone.raised, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))

        case .handoff(_, let cap, let from, let to):
            HStack(spacing: Space.xs) {
                Hairline()
                Tag(text: "\(cap) · \(from) → \(to)", tint: Palette.lilac, mono: true)
                Hairline()
            }

        case .assistant(_, let engine, let model, let text, let thinking, let tools, let ms, let cachePct, let warm):
            VStack(alignment: .leading, spacing: Space.s) {
                if !thinking.isEmpty && expandThinking {
                    Text(thinking)
                        .font(Typeface.caption)
                        .foregroundStyle(Tone.muted)
                        .padding(Space.s)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                }
                if !tools.isEmpty {
                    HStack(spacing: Space.xs) {
                        ForEach(tools.prefix(4)) { tool in
                            Tag(text: (tool.ok ? "✓ " : "✗ ") + tool.name,
                                tint: tool.ok ? Palette.running : Palette.failed, mono: true)
                        }
                    }
                }
                Text(markdownText(text))
                    .font(Typeface.body)
                    .foregroundStyle(Tone.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.xs) {
                    Text("\(engine) · \(model)")
                        .font(Typeface.caption)
                        .foregroundStyle(Tone.faint)
                    if ms > 0 {
                        Text(String(format: "%.1fs", Double(ms) / 1000.0))
                            .font(Typeface.caption.monospacedDigit())
                            .foregroundStyle(Tone.faint)
                    }
                    if cachePct > 0 {
                        Tag(text: String(format: "cache %.0f%%", cachePct),
                            tint: cachePct >= 70 ? Palette.running : Palette.attention, mono: true)
                    }
                    if warm {
                        Tag(text: "warm", tint: Palette.running, mono: true)
                    }
                }
            }

        case .notice(_, let text, let isError):
            Text(text)
                .font(Typeface.caption)
                .foregroundStyle(isError ? Palette.failed : Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inflightCard(_ cur: KumoInFlight) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                ProgressView().controlSize(.mini)
                Text(cur.route)
                    .font(Typeface.callout.weight(.medium))
                    .foregroundStyle(Palette.kumo)
                Spacer()
            }
            if !cur.thinking.isEmpty {
                Text(String(cur.thinking.suffix(220)))
                    .font(Typeface.caption)
                    .foregroundStyle(Tone.muted)
                    .lineLimit(3)
            }
            if !cur.tools.isEmpty {
                HStack(spacing: Space.xs) {
                    ForEach(cur.tools.suffix(4)) { tool in
                        Tag(text: (tool.done ? (tool.ok ? "✓ " : "✗ ") : "… ") + tool.name,
                            tint: tool.done ? (tool.ok ? Palette.running : Palette.failed) : Palette.attention,
                            mono: true)
                    }
                }
            }
            if !cur.text.isEmpty {
                Text(markdownText(cur.text))
                    .font(Typeface.body)
                    .foregroundStyle(Tone.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
    }

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.xs) {
                Menu {
                    ForEach(Self.modelChoices, id: \.id) { opt in
                        Button(opt.title) { daemon.selectedModel = opt.id }
                    }
                } label: {
                    Tag(text: daemon.selectedModel, tint: Palette.kumo, mono: true)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Pick Kumo model / 4-pool router")

                Menu {
                    ForEach(Self.effortChoices, id: \.self) { eff in
                        Button(eff) { daemon.selectedEffort = eff }
                    }
                } label: {
                    Tag(text: daemon.selectedEffort, tint: Tone.muted, mono: true)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Reasoning effort")

                Button {
                    daemon.readOnly.toggle()
                } label: {
                    Tag(text: daemon.readOnly ? "ro" : "rw", tint: daemon.readOnly ? Palette.attention : Palette.running, mono: true)
                }
                .buttonStyle(.plain)
                .help("Toggle read-only sandbox vs workspace-write")

                Spacer(minLength: Space.xs)

                Menu {
                    Button("Launch Cross-Vendor Swarm") { submit(asSwarm: true) }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || daemon.inflight != nil)
                    Button("Run 3-Vendor Research") {
                        let q = draft
                        draft = ""
                        daemon.runResearch(q)
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || daemon.inflight != nil)
                    Button("Run Cross-Family Audit (git-diff)") { daemon.runAudit(target: "git-diff") }
                        .disabled(daemon.inflight != nil)
                    Divider()
                    Button("Clean Context Restart") { daemon.restartCleanContext() }
                } label: {
                    Image(systemName: "sparkles")
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(Palette.kumo)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Swarm, research, audit & clean restart")
                .accessibilityLabel("Kumo swarm actions")
            }

            HStack(alignment: .bottom, spacing: Space.s) {
                TextField("Ask Kumo, or use ✦ menu for /swarm…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typeface.body)
                    .lineLimit(1...5)
                    .onSubmit { submit(asSwarm: false) }
                Button {
                    submit(asSwarm: false)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(Typeface.caption.weight(.bold))
                        .foregroundStyle(canSend ? Tone.floor : Tone.faint)
                        .frame(width: Size.iconButton, height: Size.iconButton)
                        .background(canSend ? Palette.accent : Tone.raised, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send to Kumo (Return)")
                .accessibilityLabel("Send to Kumo")
            }
            .padding(Space.s)
            .background(Tone.surface, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        }
        .padding(Space.m)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && daemon.inflight == nil
    }

    private func submit(asSwarm: Bool) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        if let goal = text.stripPrefix("/swarm ") ?? text.stripPrefix("@@ ") {
            daemon.sendPrompt(goal, asSwarm: true)
        } else if let q = text.stripPrefix("/r ") ?? text.stripPrefix("/research ") {
            daemon.runResearch(q)
        } else if text == "/audit" {
            daemon.runAudit(target: "git-diff")
        } else if let target = text.stripPrefix("/audit ") {
            daemon.runAudit(target: target)
        } else if text == "/restart" {
            daemon.restartCleanContext()
        } else {
            daemon.sendPrompt(text, asSwarm: asSwarm)
        }
    }

    private func markdownText(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
