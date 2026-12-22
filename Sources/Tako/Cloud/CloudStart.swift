import Foundation

/// What starting an agent in a folder costs when its project runs in the cloud, from Tako's own
/// files: asking boat could take a while, and the pane's attach checks again (`StartPermit`).
struct CloudStart: Equatable, Sendable {
    /// The project's key, as in `boxes.json`.
    var project: String
    /// Its main checkout on this Mac.
    var root: String
    /// The project is set to Cloud; false when only this start asked for it.
    var isSetting: Bool
    /// There is a key to start boxes with. Looked up only when the project isn't set to Cloud; one
    /// that is says in the pane what it lacks.
    var isSetUp = true
    /// Its box runs already, so one more agent on it starts nothing that costs money.
    var boxRuns: Bool
    var dollarsPerHour: Double
    var limit: Double
    /// What today's limit has left; nil when Tako can't read what boxes cost.
    var left: Double?

    /// Nil when the folder's agents run on this Mac and nobody asked for the cloud (`asked`).
    /// `box`: the key of the one meant, where that isn't the project's first. Blocking: asks Git.
    static func read(folder: String, asked: Bool = false, box: String? = nil, directory: URL = CloudSessions.directory, limit: Double = CloudSettings.todaysDollars,
                     now: Date = Date()) -> CloudStart? {
        let isSetting = CloudSettings.isCloud(folder: folder)
        guard isSetting || asked else { return nil }
        let isSetUp = isSetting || hasKey()
        let path = expandTilde(folder)
        let root = GitInspector.query(path)?.mainRoot ?? path
        let key = box ?? CloudProject(root: root, name: (root as NSString).lastPathComponent).key
        guard let ledger = try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger()) else {
            return CloudStart(project: key, root: root, isSetting: isSetting, isSetUp: isSetUp, boxRuns: false, dollarsPerHour: BoxLedger.dollarsPerHour, limit: limit, left: nil)
        }
        let runs = ledger.runs.filter { $0.project == key }
        let boxRuns = runs.contains { $0.isOpen(at: now) }
        // A size chosen while the box runs counts from its next start.
        let multiplier = boxRuns ? runs.last?.multiplier : CloudSettings.boxSizes[CloudProject.projectKey(of: key)]?.multiplier ?? runs.last?.multiplier
        return CloudStart(project: key, root: root, isSetting: isSetting, isSetUp: isSetUp, boxRuns: boxRuns, dollarsPerHour: BoxLedger.dollarsPerHour * (multiplier ?? 1), limit: limit,
                          left: max(0, limit - ledger.spentToday(now: now)))
    }

    /// `read` off the main thread. With no project in the cloud it answers at once.
    @MainActor
    static func look(_ folder: String, asked: Bool = false, then: @escaping @MainActor (CloudStart?) -> Void) {
        guard asked || CloudSettings.anyCloud else { return then(nil) }
        Task { @MainActor in then(await Task.detached { read(folder: folder, asked: asked) }.value) }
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

    /// The yes it was started under (`SwarmBook`), and the box it was given.
    var swarm: UUID?
    var box: String?
    /// Without a box: how many the project's agents may use at once under that yes.
    var boxes: Int?

    static let local = StartPermit(cloud: false, mayStartBox: false)

    /// Fixes where the agent runs to what was asked about, also if the project's setting changes
    /// while the launch waits in the steward's queue.
    @MainActor
    func apply(to spec: inout LaunchSpec) {
        spec.cloud = cloud
        spec.cloudBox = box
        if let boxes { BoxPlaces.shared.agree(boxes, for: spec.id) }
        if cloud && !mayStartBox { CloudSessions.startsNoBox(spec.id) }
    }
}

extension SessionStore {
    /// An agent asks to start another. In Phone Mode it starts unasked as before, except when
    /// that would start a paid box: nobody at the Mac can say yes to that. `key` names the exact
    /// request: the same one again joins the open question, and one `start` answers both.
    func askToStartAgent(_ title: String, place: String, task: String, folder: String, key: String, call: String?,
                         reply: @escaping @MainActor (ControlResponse) -> Void,
                         start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        CloudStart.look(folder) { [self] cloud in
            if let cloud, !cloud.boxRuns, isPhoneModeOn {
                return reply(.failure("this project's agents run on a cloud box that isn't running, and starting it costs money "
                    + "(\(cloud.price)). The user has to say yes to that and is away from the Mac. Do the task yourself, or ask Sumi to ask them"))
            }
            let userIsAsked = !isPhoneModeOn
            askUser(title, [place, cloud?.note].compactMap { $0 }.joined(separator: "\n") + "\n\n" + task, key: key, call: call,
                    declined: "the user declined to start that agent", reply: reply) { respond in
                start(StartPermit(cloud: cloud != nil, mayStartBox: userIsAsked), respond)
            }
        }
    }

    /// Sumi starts agents because the user asked it to, but the user may not know that this
    /// starts a box: that takes a yes of its own, at the Mac or, in Phone Mode, through Sumi.
    func permitSumiStart(in folder: String, userApproved: Bool, call: String? = nil,
                         completion: @escaping @MainActor (Result<StartPermit, DelegationError>) -> Void) {
        CloudStart.look(folder) { [self] cloud in
            guard let cloud else { return completion(.success(.local)) }
            if cloud.boxRuns { return completion(.success(StartPermit(cloud: true, mayStartBox: false))) }
            let yes = StartPermit(cloud: true, mayStartBox: true)
            if isPhoneModeOn {
                let ask = boxAsk(cloud, folder: folder)
                if let refusal = consentRefusal(ask, userApproved: userApproved) {
                    return completion(.failure(DelegationError("nothing was started: \(abbreviateHome(folder)) runs its agents on a paid cloud box "
                        + "that isn't running. " + refusal.description)))
                }
                // One yes, one start: the next time the box is stopped, it is asked about again.
                sumiConsent.forget(prefix: ask.key)
                return completion(.success(yes))
            }
            askUserForEach("Start a cloud box for Sumi's agents?", "Sumi is starting agents in \(abbreviateHome(folder)).\n\(cloud.note)",
                           key: "box|\(cloud.project)", call: call,
                           declined: "the user didn't want a cloud box started, so nothing was started") { refusal in
                if let refusal { return completion(.failure(refusal)) }
                completion(.success(yes))
            }
        }
    }

    private func boxAsk(_ cloud: CloudStart, folder: String) -> SumiAsk {
        SumiAsk(key: "box|\(cloud.project)", what: "starting a paid cloud box for \(abbreviateHome(folder))",
                question: "Start the cloud box for \(abbreviateHome(folder))? It costs about \(cloud.price), and "
                    + "\(cloud.left.map(CloudSettings.dollars) ?? "an unknown amount") of today's \(CloudSettings.dollars(cloud.limit)) limit is left.",
                then: "start_agent again with user_approved true")
    }
}
