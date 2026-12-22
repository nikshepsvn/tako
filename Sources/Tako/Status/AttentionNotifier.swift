import AppKit
import UserNotifications

/// Where banners go. The real Notification Center outside tests; the unit-test host posted
/// ~230 real banners a day, with sound, from `dev.hyperterm.app.dev`, so it gets a sink that
/// drops them (or records them, in tests that check what would be shown).
@MainActor
protocol NotificationSink: AnyObject {
    func add(_ request: UNNotificationRequest)
    func removeDelivered(_ identifiers: [String])
}

@MainActor
final class SystemNotificationSink: NotificationSink {
    func add(_ request: UNNotificationRequest) { UNUserNotificationCenter.current().add(request) }
    func removeDelivered(_ identifiers: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

@MainActor
final class RecordingNotificationSink: NotificationSink {
    private(set) var requests: [UNNotificationRequest] = []
    func add(_ request: UNNotificationRequest) { requests.append(request) }
    func removeDelivered(_ identifiers: [String]) {}
}

/// What became of one banner, for the agent that asked for it (notify_user).
enum BannerOutcome {
    case sent, held, inView, cardOnly

    var report: String {
        switch self {
        case .sent: return "notification sent, and your card is marked"
        case .held: return "your card is marked; the notification follows in a few seconds, together with other agents'"
        case .inView: return "the user has your terminal in front of them, so there was no notification; they can read what you print"
        case .cardOnly: return "your card is marked, but no notification was shown: Tako shows one per turn"
        }
    }
}

/// macOS notifications and the Dock badge. Clicking a notification focuses its session;
/// approval notifications carry Allow / Deny buttons that answer the agent directly.
@MainActor
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    var onActivate: ((UUID) -> Void)?
    var onApprovalAction: ((UUID, PromptAnswer) -> Void)?
    /// A Tako Link banner was clicked: show Sumi, where its messages and approvals are.
    var onLinkActivate: (() -> Void)?
    /// A banner about something an agent asks Tako itself to do was clicked: show the question.
    var onConfirmationActivate: (() -> Void)?
    /// The user raised today's limit for cloud boxes from its warning.
    var onCloudLimitRaised: (() -> Void)?
    /// Whether the user is looking at the session right now (its tile on screen in the key
    /// window): a banner would only repeat what they see.
    var isLooking: ((TerminalSession) -> Bool)?
    let sink: NotificationSink
    private var gate = NotificationGate()
    private var flushScheduled = false
    /// Who has a banner held at the gate, to ask when it goes out whether it is still true.
    private var held: [UUID: () -> TerminalSession?] = [:]
    /// The request each session's banner on screen is about. A banner left over from an earlier
    /// request must not answer the next one.
    private var bannerRequests: [UUID: UUID] = [:]
    /// Banners shown and held back since the last hourly health line (`takeCounts`): the gate's
    /// work, for `ht doctor`, without a log line per banner.
    private(set) var counts = (sent: 0, suppressed: 0)

    private static let approvalCategory = "dev.tako.approval"
    private static let allowAction = "allow"
    private static let denyAction = "deny"
    /// For a request too long for a banner: reading it comes before allowing it.
    private static let longApprovalCategory = "dev.tako.approval.long"
    private static let showAction = "show"
    /// Today's limit for cloud boxes is near: one press raises it until midnight.
    private static let cloudLimitCategory = "dev.tako.cloud.limit"
    private static let raiseAction = "raise-cloud-limit"

    init(sink: NotificationSink? = nil) {
        self.sink = sink ?? (TestHost.isActive ? RecordingNotificationSink() : SystemNotificationSink())
    }

    func requestAuthorization() {
        guard sink is SystemNotificationSink else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let allow = UNNotificationAction(identifier: Self.allowAction, title: "Allow", options: [])
        let deny = UNNotificationAction(identifier: Self.denyAction, title: "Deny", options: [.destructive])
        let category = UNNotificationCategory(identifier: Self.approvalCategory, actions: [allow, deny], intentIdentifiers: [], options: [])
        let show = UNNotificationAction(identifier: Self.showAction, title: "Read It", options: [.foreground])
        let long = UNNotificationCategory(identifier: Self.longApprovalCategory, actions: [show, deny], intentIdentifiers: [], options: [])
        let raise = UNNotificationAction(identifier: Self.raiseAction, title: "Raise for Today", options: [.authenticationRequired])
        let limit = UNNotificationCategory(identifier: Self.cloudLimitCategory, actions: [raise], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category, long, limit])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// `foreground` banners also show while Tako is active (for sessions you aren't looking at).
    /// Each goes through the gate: once per turn per kind, never for a session in view, and a
    /// burst becomes one banner.
    @discardableResult
    func post(session: TerminalSession, title: String, body: String, foreground: Bool,
              kind: NotificationGate.Kind, now: Date = Date()) -> BannerOutcome {
        if NSApp.isActive && !foreground || isLooking?(session) == true {
            counts.suppressed += 1
            return .inView
        }
        let item = NotificationGate.Item(sessionID: session.id, label: session.label, kind: kind, title: title, body: body)
        switch gate.offer(item, now: now) {
        case .deliver(let delivery):
            show(delivery)
            return .sent
        case .hold(let until):
            held[session.id] = { [weak session] in session }
            scheduleFlush(at: until)
            return .held
        case .drop:
            counts.suppressed += 1
            return .cardOnly
        }
    }

    /// The session's user turn began: it may tell the user each kind once more.
    func turnStarted(_ session: TerminalSession) { gate.turnStarted(session.id) }

    /// The counts so far, starting new ones.
    func takeCounts() -> (sent: Int, suppressed: Int) {
        defer { counts = (0, 0) }
        return counts
    }

    /// Sends what the gate held back, coalesced.
    func flushHeld(now: Date = Date()) {
        flushScheduled = false
        let sessions = held
        held = [:]
        let delivery = gate.flush(now: now) { item in
            guard item.kind == .needsYou else { return true }
            guard let session = sessions[item.sessionID]?() else { return false }
            // A request held since then has a banner of its own.
            let current = session.state.needsAttention && !session.hasHookApproval && self.isLooking?(session) != true
            if !current { self.counts.suppressed += 1 }
            return current
        }
        if let delivery { show(delivery) }
    }

    private func scheduleFlush(at date: Date) {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, date.timeIntervalSinceNow)) { [weak self] in
            self?.flushHeld()
        }
    }

    private func show(_ delivery: NotificationGate.Delivery) {
        counts.sent += 1
        // Held ones coalesced into this banner were suppressed as banners of their own.
        counts.suppressed += max(0, delivery.count - 1)
        deliver(identifier: UUID().uuidString, session: delivery.sessionID, title: delivery.title, body: delivery.body)
    }

    /// An approval banner, always shown: the agent is blocked until someone answers.
    func postApproval(session: TerminalSession, id: UUID, tool: String, request: RequestDetail) {
        // The dialog is on screen in front of them.
        if isLooking?(session) == true { return }
        let banner = ApprovalBanner(label: session.label, tool: tool, request: request,
                                    question: session.pendingQuestion, plan: session.pendingPlan)
        bannerRequests[session.id] = id
        let category: String?
        switch banner.answers {
        case .allowOrDeny: category = Self.approvalCategory
        case .readOrDeny: category = Self.longApprovalCategory
        case .open: category = nil
        }
        deliver(identifier: approvalIdentifier(session), session: session.id, title: banner.title, subtitle: banner.subtitle,
                body: banner.body, category: category, request: id)
        if !NSApp.isActive, sink is SystemNotificationSink { NSApp.requestUserAttention(.criticalRequest) }
    }

    /// Tako Link news, which belongs to no session: a friend's message while Sumi is away, a
    /// pair request, a message waiting for the user's approval. Always shown; `identifier`
    /// replaces an earlier banner about the same thing.
    func postLink(identifier: String, title: String, body: String) {
        deliver(identifier: "link-" + identifier, session: nil, title: title, body: body)
    }

    /// An agent asks Tako to do something that needs the user's yes, and they are in another app.
    func postConfirmation(id: UUID, title: String, body: String) {
        let shown = RequestDetail(summary: body).preview(rows: ApprovalBanner.rows, columns: ApprovalBanner.columns)
        deliver(identifier: "confirm-" + id.uuidString, session: nil, title: title,
                subtitle: shown.isWhole ? "" : ApprovalBanner.partial, body: shown.lines.joined(separator: "\n"), confirmation: true)
    }

    /// Belongs to every box, not to one agent, and replaces the earlier warning of the day.
    func postCloudLimit(_ ahead: LimitAhead) {
        deliver(identifier: "cloud-limit", session: nil, title: ahead.title, body: ahead.body, category: Self.cloudLimitCategory,
                cloudLimit: ahead.limit)
    }

    func clearConfirmation(id: UUID) { sink.removeDelivered(["confirm-" + id.uuidString]) }

    /// Allow or Deny was pressed on a banner about `request`. False when that request is no longer
    /// the one waiting, so nothing was answered.
    func answer(_ answer: PromptAnswer, session: UUID, request: UUID?) -> Bool {
        guard let request, bannerRequests[session] == request else { return false }
        onApprovalAction?(session, answer)
        return true
    }

    func clearApproval(session: TerminalSession) {
        bannerRequests[session.id] = nil
        sink.removeDelivered([approvalIdentifier(session)])
    }

    func updateBadge(count: Int) {
        guard sink is SystemNotificationSink else { return }
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    private func approvalIdentifier(_ session: TerminalSession) -> String { "approval-\(session.id.uuidString)" }

    private func deliver(identifier: String, session: UUID?, title: String, subtitle: String = "", body: String,
                         category: String? = nil, request approval: UUID? = nil, confirmation: Bool = false, cloudLimit: Double? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        var info: [String: Any] = session.map { ["session": $0.uuidString] } ?? cloudLimit.map { ["cloudLimit": $0, "offered": Date()] }
            ?? [confirmation ? "confirmation" : "link": true]
        if let approval { info["request"] = approval.uuidString }
        content.userInfo = info
        content.threadIdentifier = session?.uuidString ?? (confirmation ? "tako-confirmation" : cloudLimit != nil ? "tako-cloud" : "tako-link")
        if let category { content.categoryIdentifier = category }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        sink.add(request)
        guard sink is SystemNotificationSink else { return }
        // Approvals and confirmations ask for attention themselves, and more insistently.
        if !NSApp.isActive && approval == nil && !confirmation { NSApp.requestUserAttention(.informationalRequest) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let raw = info["session"] as? String
        let request = (info["request"] as? String).flatMap(UUID.init(uuidString:))
        let isLink = info["link"] != nil, isConfirmation = info["confirmation"] != nil
        let action = response.actionIdentifier
        let cloudLimit = info["cloudLimit"] as? Double, offered = info["offered"] as? Date
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let cloudLimit {
                    guard action == Self.raiseAction else { return NSApp.activate(ignoringOtherApps: true) }
                    if CloudSettings.raiseToday(from: cloudLimit, offered: offered ?? .distantPast) != nil { self.onCloudLimitRaised?() }
                    return
                }
                if isLink {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onLinkActivate?()
                    return
                }
                if isConfirmation {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onConfirmationActivate?()
                    return
                }
                guard let raw, let id = UUID(uuidString: raw) else { return }
                let answer: PromptAnswer? = action == Self.allowAction ? .approve : action == Self.denyAction ? .deny : nil
                if let answer, self.answer(answer, session: id, request: request) { return }
                // Clicked, or about a request that is no longer the one waiting: show what is.
                NSApp.activate(ignoringOtherApps: true)
                self.onActivate?(id)
            }
        }
        completionHandler()
    }
}
