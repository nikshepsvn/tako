import AppKit
import Combine
import IOKit.ps

/// How often to read the process table. The poll finds ports, running commands and quiet exits;
/// "needs you" and finished turns come from hooks, and a CLI's exit from the kernel, whatever the
/// rate. So while nobody is looking it can be slow and let the Mac sleep between.
enum PollPace {
    struct Conditions: Equatable {
        /// Tako is the front app.
        var active = true
        /// Behind another app, but a window of it can still be seen.
        var visible = true
        /// Something is waiting for the next poll: an agent starting or waking, a queued message.
        var pending = false
        /// On battery or in Low Power Mode.
        var savingPower = false
    }

    static func interval(_ now: Conditions) -> TimeInterval {
        if now.active { return 2.5 }
        // What agents wait for keeps the pace it always had in the background.
        if now.pending { return 5 }
        return (now.visible ? 5 : 15) * (now.savingPower ? 2 : 1)
    }

    /// Plugged in, or a Mac with no battery, is false.
    static func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPMBatteryPowerKey
    }
}

/// When the poll also reads diff numbers and work at risk: working agents and the one on screen
/// about every 10 s, all agents about once a minute (idle ones also refresh on their Stop hook).
/// Goes by the clock, not by counting polls, whose pace varies; it can't run more often than they do.
struct DiffPace {
    enum Turn { case activeAgents, everyAgent }

    /// Polls don't land exactly on the interval: one this close counts, instead of the next.
    private static let slack: TimeInterval = 1
    private var active: TimeInterval?
    private var every: TimeInterval?

    /// What this poll should read. The first one only starts the clock: launch has enough to do.
    mutating func next(at now: TimeInterval) -> Turn? {
        guard let active, let every else {
            (self.active, self.every) = (now, now)
            return nil
        }
        guard now - active >= 10 - Self.slack else { return nil }
        self.active = now
        guard now - every >= 60 - Self.slack else { return .activeAgents }
        self.every = now
        return .everyAgent
    }
}

/// Keeps the inspector at `PollPace`'s rate as the app, its windows, its agents and the power
/// supply change.
@MainActor
final class InspectorPace {
    private let inspector: ProcessInspector
    private weak var store: SessionStore?
    private var current = PollPace.interval(.init())
    private var watching: Set<AnyCancellable> = []

    init(inspector: ProcessInspector, store: SessionStore) {
        self.inspector = inspector
        self.store = store
        let center = NotificationCenter.default
        let changes: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSApplication.didHideNotification, NSApplication.didUnhideNotification,
            NSWindow.didChangeOcclusionStateNotification, .NSProcessInfoPowerStateDidChange,
        ]
        for name in changes {
            center.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
                .store(in: &watching)
        }
        // An agent started, or a message queued for one, while Tako is hidden: `@Published` tells
        // before the value is set, so this looks again on the next pass of the main queue.
        store.$sessions
            .map { sessions in
                Publishers.MergeMany(sessions.map { $0.$state.map { _ in () }.merge(with: $0.$queue.map { _ in () }, $0.$isWaking.map { _ in () }) })
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            .store(in: &watching)
    }

    /// Also called after each poll, for what no notification tells: the charger, and waits that ended.
    func refresh() {
        let next = PollPace.interval(conditions())
        guard next != current else { return }
        let faster = next < current
        current = next
        // Speeding up means someone looked or something is waiting: the first poll runs now.
        inspector.setInterval(next, pollNow: faster)
    }

    private func conditions() -> PollPace.Conditions {
        guard !NSApp.isActive else { return .init() }
        // The menu-bar item is a window too, on screen whatever covers Tako.
        let visible = NSApp.windows.contains { $0.isVisible && $0.level.rawValue < NSWindow.Level.statusBar.rawValue && $0.occlusionState.contains(.visible) }
        return .init(active: false, visible: visible, pending: isPending,
                     savingPower: ProcessInfo.processInfo.isLowPowerModeEnabled || PollPace.onBattery())
    }

    private var isPending: Bool {
        guard let store else { return false }
        return Steward.shared.queuedLaunches > 0 || store.sessions.contains { session in
            session.state == .starting || session.isWaking || session.resumeAwaitsExit || !session.pendingMessages.isEmpty
                // Its first screens (trust, sign-in) are read by the poll.
                || Date().timeIntervalSince(session.createdAt) < 120
                || session.fellAsleepAt.map { Date().timeIntervalSince($0) < 30 } == true
                // The poll is what asks a cloud box about its agent.
                || session.spec.isCloud
        }
    }
}
