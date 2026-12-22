import Foundation

/// Watches Codex and agy while they start. They have no hook that says "ready", so only their
/// screen shows it; looked at with the 2.5 s process poll alone, a ready agent (or one stopped at
/// its trust prompt) sat unnoticed for seconds. Runs only while one is starting.
@MainActor
final class StartupWatch {
    static let interval: TimeInterval = 0.4
    /// After this the ordinary poll takes over: a CLI that slow isn't about to be ready.
    static let limit: TimeInterval = 60
    /// Listing processes costs far more than reading a screen, so it waits this long between looks.
    static let processInterval: TimeInterval = 1

    typealias Snapshots = [String: ProcessSnapshot]
    private let sessions: () -> [TerminalSession]
    private let processes: (@escaping @MainActor (Snapshots) -> Void) -> Void
    private let found: (TerminalSession, ProcessSnapshot?) -> Void
    private var timer: Timer?
    private var lookedAt = Date.distantPast

    init(sessions: @escaping () -> [TerminalSession],
         processes: @escaping (@escaping @MainActor (Snapshots) -> Void) -> Void,
         found: @escaping (TerminalSession, ProcessSnapshot?) -> Void) {
        self.sessions = sessions
        self.processes = processes
        self.found = found
    }

    var isRunning: Bool { timer != nil }

    func begin() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func check() {
        let starting = sessions().filter(Self.isStarting)
        guard !starting.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        for session in starting { session.checkTrustPrompt() }
        // The prompt alone isn't enough: a resumed terminal can show an old one, so its process
        // must be there too, as the poll has it.
        let drawn = starting.filter { $0.state == .starting && $0.showsAgentPrompt }
        guard !drawn.isEmpty, Date().timeIntervalSince(lookedAt) >= Self.processInterval else { return }
        lookedAt = Date()
        processes { [found] snapshots in
            for session in drawn where session.state == .starting {
                guard let snapshot = snapshots[session.id.uuidString] else { continue }
                found(session, snapshot)
            }
        }
    }

    /// Starting, or stopped at the trust prompt before it ever got ready. Cloud agents aren't on
    /// this Mac; their box is polled.
    static func isStarting(_ session: TerminalSession) -> Bool {
        guard session.kind.adapter?.reportsStart == false, !session.spec.isCloud, !session.isAsleep,
              Date().timeIntervalSince(session.stateChangedAt) < limit else { return false }
        return session.state == .starting || session.state == .needsInput(TerminalSession.trustReason)
    }
}
