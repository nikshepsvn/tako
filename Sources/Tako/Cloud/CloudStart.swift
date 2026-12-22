import Foundation

/// What starting an agent in a folder costs when its project runs in the cloud, from Tako's own
/// files: asking boat could take a while, and the pane's attach checks again (`StartPermit`).
struct CloudStart: Equatable, Sendable {
    /// The project's key, as in `boxes.json`.
    var project: String
    /// Its box runs already, so one more agent on it starts nothing that costs money.
    var boxRuns: Bool
    var dollarsPerHour: Double
    var limit: Double
    /// What today's limit has left; nil when Tako can't read what boxes cost.
    var left: Double?

    /// Nil when the folder's agents run on this Mac. Blocking: asks Git.
    static func read(folder: String, directory: URL = CloudSessions.directory, limit: Double = CloudSettings.dailyDollars,
                     now: Date = Date()) -> CloudStart? {
        guard CloudSettings.isCloud(folder: folder) else { return nil }
        let path = expandTilde(folder)
        let root = GitInspector.query(path)?.mainRoot ?? path
        let key = CloudProject(root: root, name: (root as NSString).lastPathComponent).key
        guard let ledger = try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger()) else {
            return CloudStart(project: key, boxRuns: false, dollarsPerHour: BoxLedger.dollarsPerHour, limit: limit, left: nil)
        }
        let runs = ledger.runs.filter { $0.project == key }
        return CloudStart(project: key, boxRuns: runs.contains { $0.isOpen(at: now) },
                          dollarsPerHour: BoxLedger.dollarsPerHour * (runs.last?.multiplier ?? 1), limit: limit,
                          left: max(0, limit - ledger.spentToday(now: now)))
    }

    /// `read` off the main thread. With no project in the cloud it answers at once.
    @MainActor
    static func look(_ folder: String, then: @escaping @MainActor (CloudStart?) -> Void) {
        guard CloudSettings.anyCloud else { return then(nil) }
        Task { @MainActor in then(await Task.detached { read(folder: folder) }.value) }
    }

    var price: String { String(format: "$%.3f an hour", dollarsPerHour) }

    /// For the confirmation: that it costs money, how much, and what is left of today's limit.
    var note: String {
        let budget = left.map { "\(CloudSettings.dollars($0)) of today's \(CloudSettings.dollars(limit)) limit is left" }
            ?? "Tako can't read what boxes have cost today, so no box can start until that is fixed"
        return "Runs on a paid cloud box: about \(price). \(budget). "
            + (boxRuns ? "The project's box is already running." : "This starts the project's box.")
    }
}

/// What the user agreed to for an agent they didn't start themselves.
struct StartPermit: Equatable {
    var cloud: Bool
    /// The user said yes to a box that costs money. Without it the agent only joins a running one:
    /// a box that stops before the agent starts stays stopped until Return in its pane.
    var mayStartBox: Bool

    static let local = StartPermit(cloud: false, mayStartBox: false)

    /// Fixes where the agent runs to what was asked about, also if the project's setting changes
    /// while the launch waits in the steward's queue.
    @MainActor
    func apply(to spec: inout LaunchSpec) {
        spec.cloud = cloud
        if cloud && !mayStartBox { CloudSessions.startsNoBox(spec.id) }
    }
}

/// Sumi's open questions about boxes.
@MainActor
enum BoxQuestions {
    /// When Sumi was told to ask the user about a project's box. Only a prompt after that answers it.
    static var askedAt: [String: Date] = [:]
    /// Starts waiting on the dialog for a project's box: one question however many ask.
    static var waiting: [String: [(Bool) -> Void]] = [:]
}

extension SessionStore {
    /// An agent asks to start another. In Phone Mode it starts unasked as before, except when
    /// that would start a paid box: nobody at the Mac can say yes to that.
    func askToStartAgent(_ title: String, place: String, task: String, folder: String,
                         completion: @escaping @MainActor (Result<StartPermit, DelegationError>) -> Void) {
        CloudStart.look(folder) { [self] cloud in
            if let cloud, !cloud.boxRuns, isPhoneModeOn {
                return completion(.failure(DelegationError("this project's agents run on a cloud box that isn't running, and starting it costs money "
                    + "(\(cloud.price)). The user has to say yes to that and is away from the Mac. Do the task yourself, or ask Sumi to ask them")))
            }
            let userIsAsked = !isPhoneModeOn
            confirmUnlessPhoneMode(title, [place, cloud?.note].compactMap { $0 }.joined(separator: "\n") + "\n\n" + task) { approved in
                completion(approved ? .success(StartPermit(cloud: cloud != nil, mayStartBox: userIsAsked))
                    : .failure(DelegationError("the user declined to start that agent")))
            }
        }
    }

    /// Sumi starts agents because the user asked it to, but the user may not know that this
    /// starts a box: that takes a yes of its own, at the Mac or, in Phone Mode, through Sumi.
    func permitSumiStart(in folder: String, userApproved: Bool,
                         completion: @escaping @MainActor (Result<StartPermit, DelegationError>) -> Void) {
        CloudStart.look(folder) { [self] cloud in
            guard let cloud else { return completion(.success(.local)) }
            if cloud.boxRuns { return completion(.success(StartPermit(cloud: true, mayStartBox: false))) }
            let yes = StartPermit(cloud: true, mayStartBox: true)
            if isPhoneModeOn {
                if userApproved, userAnsweredAboutBox(cloud.project) {
                    BoxQuestions.askedAt[cloud.project] = nil
                    return completion(.success(yes))
                }
                BoxQuestions.askedAt[cloud.project] = Date()
                return completion(.failure(DelegationError("nothing was started: \(abbreviateHome(folder)) runs its agents on a paid cloud box that isn't running. "
                    + "Tell the user it costs about \(cloud.price) (\(cloud.left.map(CloudSettings.dollars) ?? "an unknown amount") of today's "
                    + "\(CloudSettings.dollars(cloud.limit)) limit is left) and ask whether to start it; "
                    + "once they say yes, call start_agent again with user_approved true")))
            }
            askAboutBox(cloud, folder: folder) { approved in
                completion(approved ? .success(yes) : .failure(DelegationError("the user didn't want a cloud box started, so nothing was started")))
            }
        }
    }

    /// The user wrote to Sumi after it was told to ask, and nothing else has since: a yes given
    /// earlier in the same turn was to something else.
    private func userAnsweredAboutBox(_ project: String) -> Bool {
        guard userRequestRefusal(true) == nil, let asked = BoxQuestions.askedAt[project],
              let prompt = sumi?.timeline.last(where: { $0.kind == .prompt }) else { return false }
        return prompt.date > asked
    }

    private func askAboutBox(_ cloud: CloudStart, folder: String, then: @escaping (Bool) -> Void) {
        let key = cloud.project
        if BoxQuestions.waiting[key] != nil { BoxQuestions.waiting[key]?.append(then); return }
        BoxQuestions.waiting[key] = [then]
        confirm("Start a cloud box for Sumi's agents?", "Sumi is starting agents in \(abbreviateHome(folder)).\n\(cloud.note)") { approved in
            (BoxQuestions.waiting.removeValue(forKey: key) ?? []).forEach { $0(approved) }
        }
    }
}
