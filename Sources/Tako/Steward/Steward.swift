import AppKit
import Combine

/// What the user lets the steward do, kept in UserDefaults.
struct StewardPolicy: Codable, Equatable {
    /// Agents allowed at work at once; nil leaves it to memory.
    var maxActiveAgents: Int?
    /// Session labels or ids treated as focused: never backgrounded.
    var pinned: Set<String> = []

    private static let key = "stewardPolicy"

    static func load(_ defaults: UserDefaults = .standard) -> StewardPolicy {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(StewardPolicy.self, from: $0) } ?? StewardPolicy()
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// The machine and every session as the steward sees them, for Sumi.
struct MachineStatus: Codable, Equatable {
    struct Session: Codable, Equatable {
        var id: String
        var label: String
        var band: Band
        var footprintBytes: UInt64
        var cpuPercent: Double?
        var lowered: Bool
        var escalation: Escalation?
    }

    var pressure: MemoryPressure
    var thermal: Thermal
    var lowPower: Bool
    var freeBytes: UInt64
    var totalBytes: UInt64
    var admissionOK: Bool
    var queuedLaunches: Int
    var heavySlotsUsed: Int
    var heavySlotsTotal: Int
    var heavyWaiting: Int
    var sessions: [Session]
    /// Tako's Chromium, shared by every browser tile.
    var browserProcesses = 0
    var browserBytes: UInt64 = 0
    /// Tako's own footprint, browsers excluded.
    var takoBytes: UInt64 = 0
    var diskFreeBytes: UInt64 = 0
    var diskTotalBytes: UInt64 = 0
    /// What to do about a disk that is short of space; nil while it isn't.
    var diskWarning: String?
}

/// Keeps the Mac responsive while agents run, without an LLM: measures each session's process
/// tree on every inspector tick, backgrounds what nobody is waiting on, admits new agents only
/// when memory allows, rations heavy jobs, and reports runaways and sleepers to whoever listens.
@MainActor
final class Steward: ObservableObject {
    static let shared = Steward()

    struct Sample: Equatable {
        var footprint: UInt64
        var cpuPercent: Double?
        var band: Band
        var lowered: Bool
    }

    private(set) var samples: [UUID: Sample] = [:] {
        didSet {
            let next = samples.mapValues(Readout.init)
            if readouts != next { readouts = next }
        }
    }
    /// What the inspector shows for each session. CPU differs on every tick, so only a change to
    /// the shown text redraws the row.
    @Published private(set) var readouts: [UUID: Readout] = [:]

    struct Readout: Equatable {
        var text: String
        var lowered: Bool

        init(_ sample: Sample) {
            var parts = [ByteCountFormatter.string(fromByteCount: Int64(sample.footprint), countStyle: .memory)]
            if let cpu = sample.cpuPercent { parts.append("\(Int(cpu.rounded()))% CPU") }
            if sample.lowered { parts.append("background") }
            text = parts.joined(separator: " · ")
            lowered = sample.lowered
        }
    }
    /// Open escalations, one per session and kind; each clears when its condition does.
    var escalations: [Escalation] { escalationTracker.active + [tako.warning, diskWarning].compactMap { $0 } }
    /// Called once per new escalation. The steward never acts on it.
    var onEscalation: ((Escalation) -> Void)?
    /// Called once when an idle, hidden session has been quiet for `sleepAfter`.
    /// Returns whether the session fell asleep; when not, the steward offers it again later.
    var onSleepCandidate: ((TerminalSession) -> Bool)?
    var policy = StewardPolicy.load() {
        didSet { policy.save(); rebalance() }
    }
    var sleepAfter: TimeInterval {
        get { sleepTracker.after }
        set { sleepTracker.after = newValue }
    }

    private weak var store: SessionStore?
    private var trees: [UUID: Set<pid_t>] = [:]
    private var meters: [UUID: CPUMeter] = [:]
    /// CPU of what an agent started (builds, servers, tests), leaving out the CLI itself, its
    /// shells and Tako's helpers: an idle Claude still redraws its screen at a few percent.
    private var workMeters: [UUID: CPUMeter] = [:]
    private var lowered: [UUID: Set<pid_t>] = [:]
    private var escalationTracker = EscalationTracker()
    private var tako = TakoFootprint()
    private var trend = FootprintTrend()
    /// When this run began, on the uptime clock, for the hourly footprint line and `ht doctor`.
    private let startedUptime = ProcessInfo.processInfo.systemUptime
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime - startedUptime }
    /// Tako's own footprint at the last tick, for the inspector and `ht machine`.
    @Published private(set) var takoBytes: UInt64 = 0
    private var disk = DiskWatch()
    /// The open disk warning, for the footer and the machine popover. Republished only when its
    /// level or its rounded size changes.
    @Published private(set) var diskWarning: Escalation?
    /// What Tako could free, measured when the disk warning was raised.
    private var reclaimable: Reclaimable?
    /// When old checkpoints were last looked at. Launch does it too, so the first tick only
    /// starts the clock.
    private var checkpointsPrunedAt: Date?
    private var sleepTracker = SleepTracker()
    private var heavy = HeavyQueue(capacity: 1)
    /// Tells at once when a job's process ends, waiting or running, so the next one starts then
    /// rather than at the next tick.
    private var heavyExits: [pid_t: DispatchSourceProcess] = [:]
    private var launches: [() -> Void] = []
    /// Launches let through recently whose memory hasn't shown up in a sample yet.
    private var reservations: [Date] = []
    private var pressureSource: DispatchSourceMemoryPressure?
    private var observers: Set<AnyCancellable> = []

    init() { updateHeavyCapacity() }

    func start(store: SessionStore) {
        self.store = store
        store.$selectedID.combineLatest(store.$layout).dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.rebalance() } }
            .store(in: &observers)
        // An agent starting or finishing work changes its band.
        store.$sessions
            .map { sessions in Publishers.MergeMany(sessions.map { $0.$state.dropFirst().map { _ in () } }) }
            .switchToLatest()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.rebalance() } }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.conditionsChanged() }
            .store(in: &observers)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.conditionsChanged() } }
        source.resume()
        pressureSource = source
    }

    // MARK: - Tick

    /// One inspector tick: sample every session's tree, then band, prioritize and report.
    func update(_ snapshots: [String: ProcessSnapshot]) {
        guard let store else { return }
        let now = Date()
        let clock = ProcessInfo.processInfo.systemUptime
        let thermal = Thermal(ProcessInfo.processInfo.thermalState)
        let focused = focusedIDs(store)
        let awake = heldAwakeIDs(store)
        let pressure = MemoryPressure.current()
        var next: [UUID: Sample] = [:]
        for session in store.sessions {
            let key = session.id.uuidString
            guard let tree = snapshots[key]?.pids, !tree.isEmpty else {
                forget(session.id)
                continue
            }
            trees[session.id] = tree
            var footprint: UInt64 = 0
            var times: [pid_t: UInt64] = [:]
            var work: [pid_t: UInt64] = [:]
            for pid in tree {
                guard let usage = ProcessUsage.read(pid) else { continue }
                footprint += usage.footprint
                times[pid] = usage.cpuNanoseconds
                let name = ProcessUsage.name(pid)
                let script = name == "node" ? ProcessInspector.shared.arguments(pid)?.dropFirst().first : nil
                if !StewardRules.isAgentMachinery(name: name, path: ProcessUsage.path(pid), script: script) {
                    work[pid] = usage.cpuNanoseconds
                }
            }
            let cpu = meters[session.id, default: CPUMeter()].update(times, at: clock)
            let workCPU = workMeters[session.id, default: CPUMeter()].update(work, at: clock)
            let band = band(of: session, focused: focused)
            let isLowered = prioritize(session.id, lower: StewardRules.shouldLower(band, thermal: thermal))
            next[session.id] = Sample(footprint: footprint, cpuPercent: cpu, band: band, lowered: isLowered)

            let agentIdle = session.kind.isAgent && session.state == .idle && session.runningSubagents.isEmpty
            // Children's CPU, not the CLI's: an idle Claude redrawing its screen isn't a runaway.
            for escalation in escalationTracker.update(sessionID: key, label: session.label, footprint: footprint,
                                                       cpu: workCPU, agentIdle: agentIdle, pressure: pressure, now: now) {
                onEscalation?(escalation)
            }
            let sleepBand = StewardRules.band(state: session.state, isAgent: true, focused: awake.contains(session.id))
            if session.kind.isAgent, sleepTracker.update(sessionID: key, band: sleepBand, cpu: workCPU, now: now) {
                if onSleepCandidate?(session) != true { sleepTracker.retry(key, now: now) }
            }
        }
        let live = Set(store.sessions.map(\.id))
        for id in Set(trees.keys).union(meters.keys).subtracting(live) { forget(id) }
        if samples != next { samples = next }
        measureTako(now: now)
        measureDisk(store, now: now)
        if let last = checkpointsPrunedAt, now.timeIntervalSince(last) >= 24 * 3600 {
            checkpointsPrunedAt = now
            store.pruneOldCheckpoints()
        } else if checkpointsPrunedAt == nil {
            checkpointsPrunedAt = now
        }
        conditionsChanged()
    }

    /// The footer shows a short disk at once; Sumi is told once what Tako could free is known.
    private func measureDisk(_ store: SessionStore, now: Date) {
        guard let space = DiskWatch.read() else { return }
        let raised = disk.update(space, now: now)
        if disk.warning == nil { reclaimable = nil }
        showDiskWarning()
        guard raised != nil else { return }
        store.measureReclaimable { [weak self, weak store] found in
            guard let self, let store, self.disk.warning != nil else { return }
            // What looks unused may be a saved session's that couldn't be read.
            self.reclaimable = store.restoration.hidesSessions ? found.withoutWorktrees() : found
            self.showDiskWarning()
            if let told = self.diskWarning { self.onEscalation?(told) }
        }
    }

    private func showDiskWarning() {
        var next = disk.warning
        if let reclaimable { next?.message += " " + reclaimable.describe() }
        let unchanged = next?.kind == diskWarning?.kind && next?.message == diskWarning?.message
        if !unchanged { diskWarning = next }
    }

    private func measureTako(now: Date) {
        if let warning = tako.update(TakoFootprint.current(), now: now) { onEscalation?(warning) }
        // Published in 64 MB steps so the readout doesn't redraw on every tick.
        let rounded = (tako.bytes >> 26) << 26
        if takoBytes != rounded { takoBytes = rounded }
        recordTrend(now: now)
    }

    /// The hourly footprint line, and the one breakdown per run past the high-water mark, taken
    /// off the main thread.
    private func recordTrend(now: Date) {
        let due = trend.update(tako.bytes, now: now)
        let size = ByteCountFormatter.string(fromByteCount: Int64(tako.bytes), countStyle: .memory)
        if due.log {
            let fields = FootprintTrend.fields(footprint: tako.bytes, sessions: store?.sessions.count ?? 0, uptime: uptime,
                                               notifications: store?.notifier.takeCounts() ?? (0, 0))
            EventLog.record("footprint", "Tako uses \(size)", fields: fields)
        }
        guard due.breakdown else { return }
        let bytes = tako.bytes
        DispatchQueue.global(qos: .utility).async {
            EventLog.record("footprint", "passed \(FootprintTrend.highWater >> 20) MB at \(size): breakdown",
                            fields: ["footprint": bytes, "breakdown": MemoryBreakdown.capture()])
        }
    }

    /// Between ticks: keeps each sampled session's tree current, so children started since the
    /// last tick are backgrounded with it.
    func refreshTrees(_ snapshots: [String: ProcessSnapshot]) {
        var changed = false
        for (id, tree) in trees {
            guard let pids = snapshots[id.uuidString]?.pids, !pids.isEmpty, pids != tree else { continue }
            trees[id] = pids
            changed = true
        }
        if changed { rebalance() }
    }

    private func forget(_ id: UUID) {
        meters[id] = nil
        workMeters[id] = nil
        if lowered.removeValue(forKey: id) != nil {
            for pid in trees[id] ?? [] { Priority.restore(pid) }
        }
        trees[id] = nil
        escalationTracker.forget(id.uuidString)
        sleepTracker.forget(id.uuidString)
    }

    /// On screen, selected, Sumi, or pinned by the policy.
    private func focusedIDs(_ store: SessionStore) -> Set<UUID> {
        heldAwakeIDs(store).union(store.visibleIDs)
    }

    /// What sleep leaves alone: the selected tile, Sumi and pinned sessions. A tile that
    /// is merely on screen can sleep, since it keeps showing its last screen and wakes on a key.
    private func heldAwakeIDs(_ store: SessionStore) -> Set<UUID> {
        var ids = Set<UUID>()
        if let selected = store.selectedID { ids.insert(selected) }
        // A detached window that is on screen is being watched even when it isn't the selection.
        for session in store.sessions where session.isDetached && session.surface.window?.isVisible == true {
            ids.insert(session.id)
        }
        for session in store.sessions where session.isSumi || policy.pinned.contains(session.label)
            || policy.pinned.contains(session.id.uuidString) {
            ids.insert(session.id)
        }
        return ids
    }

    private func band(of session: TerminalSession, focused: Set<UUID>) -> Band {
        StewardRules.band(state: session.state, isAgent: session.kind.isAgent, focused: focused.contains(session.id))
    }

    /// Re-bands from the last sample when focus moves, so a session brought on screen is
    /// restored now rather than at the next tick.
    private func rebalance() {
        guard let store else { return }
        let thermal = Thermal(ProcessInfo.processInfo.thermalState)
        let focused = focusedIDs(store)
        var next = samples
        for session in store.sessions {
            guard var sample = next[session.id] else { continue }
            sample.band = band(of: session, focused: focused)
            sample.lowered = prioritize(session.id, lower: StewardRules.shouldLower(sample.band, thermal: thermal))
            next[session.id] = sample
        }
        if samples != next { samples = next }
    }

    /// Backgrounds a tree's processes not yet lowered (new descendants included), or restores the
    /// whole tree, children that inherited the background state included. Returns whether lowered.
    private func prioritize(_ id: UUID, lower: Bool) -> Bool {
        let tree = trees[id] ?? []
        if lower {
            var done = lowered[id] ?? []
            for pid in tree.subtracting(done) where !Priority.isExempt(pid) {
                if Priority.lower(pid) { done.insert(pid) }
            }
            lowered[id] = done.intersection(tree)
            return true
        }
        if lowered.removeValue(forKey: id) != nil {
            for pid in tree { Priority.restore(pid) }
        }
        return false
    }

    private func conditionsChanged() {
        updateHeavyCapacity()
        heavy.reap()
        drainLaunches()
        // Thermal state decides what is backgrounded.
        rebalance()
    }

    private func updateHeavyCapacity() {
        heavy.setCapacity(StewardRules.heavySlots(performanceCores: HostMemory.performanceCores,
                                                  pressure: MemoryPressure.current(),
                                                  thermal: Thermal(ProcessInfo.processInfo.thermalState)))
    }

    // MARK: - Admission

    /// Whether one more agent fits: memory pressure is normal, the free headroom covers the
    /// typical agent's footprint (p75 × 1.2) for it and any launch still warming up, and the
    /// policy's agent cap isn't reached.
    func canLaunchAgent() -> Bool { launchBlocker() == nil }

    /// Why a new agent would wait right now, or nil. Sumi doesn't count toward the cap,
    /// and a launch stops being reserved once its session is starting (it's counted there).
    func launchBlocker() -> String? {
        reservations.removeAll { Date().timeIntervalSince($0) > 10 }
        // A cloud agent works on its box, not here.
        let sessions = (store?.sessions ?? []).filter { $0.kind.isAgent && !$0.isSumi && !$0.spec.isCloud }
        let footprints = sessions.compactMap { samples[$0.id]?.footprint }
        let active = sessions.filter { $0.state == .working || $0.state == .starting }.count
        let recent = sessions.filter { Date().timeIntervalSince($0.createdAt) < 10 }.count
        return Admission.blocker(available: HostMemory.availableBytes(), pressure: MemoryPressure.current(),
                                 estimate: Admission.estimate(footprints), reserved: max(0, reservations.count - recent),
                                 activeAgents: active, maxActiveAgents: policy.maxActiveAgents)
    }

    /// Runs `work` now when an agent fits, otherwise in order once headroom returns.
    func enqueueLaunch(_ work: @escaping () -> Void) {
        launches.append(work)
        drainLaunches()
    }

    var queuedLaunches: Int { launches.count }

    /// Starts queued launches that fit now. Cheap, so it runs on every poll, not only on a tick.
    func drainLaunches() {
        while !launches.isEmpty, canLaunchAgent() {
            reservations.append(Date())
            launches.removeFirst()()
        }
    }

    // MARK: - Heavy jobs

    /// `ht heavy`: acquire replies once a slot is free; the slot frees on release or when the
    /// holder process exits. The holder is the kernel's peer pid when the server knows it, so a
    /// caller can't lease or release slots for other processes; `request.pid` is the fallback.
    /// `place` answers with where the caller stands in the queue.
    func handleHeavy(_ request: ControlRequest, caller: CallerIdentity = .unknown, peer: pid_t? = nil, reply: @escaping ControlServer.Reply) {
        let pid: pid_t
        if let peer, peer > 0 {
            pid = peer
        } else if let raw = request.pid, raw > 0 {
            pid = pid_t(raw)
        } else {
            reply(.failure("heavy needs the holder's pid")); return
        }
        switch request.text ?? "acquire" {
        case "acquire":
            guard HeavyQueue.isAlive(pid) else { reply(.failure("no such process")); return }
            heavy.reap()
            let label = heavyLabel(caller), asked = Date()
            // Other agents read this, so only a short single line of what the caller sent.
            let command = request.command?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(60)) }
            heavy.acquire(pid, ancestors: HeavyQueue.ancestors(of: pid), job: .init(label: label, command: command)) {
                Self.logHeavyWait(label, since: asked, "waited %@ for a heavy-job slot")
                reply(.success(text: "granted"))
            }
            if heavy.jobs[pid] != nil { releaseHeavy(whenExited: pid) }
        case "place":
            reply(.success(text: heavy.place(of: pid)))
        case "release":
            heavy.release(pid)
            reply(.success())
        default:
            reply(.failure("heavy takes acquire, place or release"))
        }
    }

    private func heavyLabel(_ caller: CallerIdentity) -> String? {
        guard case .session(let id) = caller else { return nil }
        return store?.sessions.first { $0.id.uuidString == id }?.label
    }

    private func releaseHeavy(whenExited pid: pid_t) {
        guard heavyExits[pid] == nil else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.heavyExits.removeValue(forKey: pid)?.cancel()
                if self.heavy.place(of: pid) != nil, let job = self.heavy.jobs[pid] {
                    Self.logHeavyWait(job.label, since: job.since, "gave up after waiting %@ for a heavy-job slot; its command never started")
                }
                // Not `reap`: until its parent collects it, an exited process still looks alive.
                self.heavy.release(pid)
            }
        }
        source.resume()
        heavyExits[pid] = source
    }

    /// Waits worth knowing about, in events.jsonl.
    private static func logHeavyWait(_ label: String?, since: Date, _ format: String) {
        let waited = Date().timeIntervalSince(since)
        guard waited >= 1 else { return }
        EventLog.record("heavy", session: label, String(format: format, HeavyQueue.span(waited)), fields: ["waited": Int(waited)])
    }

    // MARK: - Status

    /// Tako's MCP helpers (`ht mcp`, `ht mcp-lazy`, `ht browser-mcp`) in each session's tree as of
    /// the last tick, for `ht doctor`: a leak there multiplies by every agent.
    func helperCounts() -> [UUID: Int] {
        trees.mapValues { pids in
            pids.filter { pid in
                guard ProcessUsage.name(pid) == "ht", let argv = ProcessInspector.shared.arguments(pid), argv.count > 1 else { return false }
                return ["mcp", "mcp-lazy", "browser-mcp"].contains(argv[1])
            }.count
        }
    }

    /// The heavy-job queue alone: `status()` also lists processes, too much for every list_terminals.
    var heavyJobs: (running: Int, slots: Int, waiting: Int) { (heavy.holders.count, heavy.capacity, heavy.waiting) }

    func status() -> MachineStatus {
        let sessions = (store?.sessions ?? []).compactMap { session -> MachineStatus.Session? in
            guard let sample = samples[session.id] else { return nil }
            let key = session.id.uuidString
            return MachineStatus.Session(id: key, label: session.label, band: sample.band, footprintBytes: sample.footprint,
                                         cpuPercent: sample.cpuPercent, lowered: sample.lowered,
                                         escalation: escalations.first { $0.sessionID == key })
        }
        let browser = ProcessUsage.browserProcesses()
        var status = MachineStatus(pressure: MemoryPressure.current(), thermal: Thermal(ProcessInfo.processInfo.thermalState),
                             lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                             freeBytes: HostMemory.availableBytes(), totalBytes: HostMemory.totalBytes,
                             admissionOK: canLaunchAgent(), queuedLaunches: launches.count,
                             heavySlotsUsed: heavy.holders.count, heavySlotsTotal: heavy.capacity,
                             heavyWaiting: heavy.waiting, sessions: sessions)
        status.browserProcesses = browser.count
        status.browserBytes = browser.footprint
        status.takoBytes = tako.bytes
        status.diskFreeBytes = disk.space.free
        status.diskTotalBytes = disk.space.total
        status.diskWarning = diskWarning?.message
        return status
    }
}
