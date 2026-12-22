import Foundation

/// Where start_agent may be told to run a helper; left out, the project's setting decides.
enum HelperPlace: String {
    case mac, cloud

    static func read(_ name: String?) -> Result<HelperPlace?, DelegationError> {
        guard let name, !name.isEmpty else { return .success(nil) }
        guard let place = HelperPlace(rawValue: name) else { return .failure(DelegationError("where must be mac or cloud")) }
        return .success(place)
    }

    /// `LaunchSpec.cloud` for it: nil until the project's setting is looked up.
    static func isCloud(_ place: HelperPlace?) -> Bool? { place.map { $0 == .cloud } }
}

/// The numbers in the question about cloud helpers, as the user last set them.
@MainActor
final class SwarmOffer {
    var terms: SwarmTerms
    let mostBoxes: Int
    let mostDollars: Double
    /// How many starts wait for the answer, and whether it has been acted on.
    fileprivate(set) var waiting = 0
    fileprivate var isOpened = false

    init(_ terms: SwarmTerms, mostBoxes: Int, mostDollars: Double) {
        self.mostBoxes = max(1, mostBoxes)
        self.mostDollars = max(SwarmTerms.leastDollars, mostDollars)
        self.terms = terms.within(boxes: mostBoxes, dollars: mostDollars)
    }
}

/// An agent's start_agent call, as far as asking the user and placing the helper needs it.
@MainActor
struct HelperStart {
    var parent: TerminalSession
    var title: String
    var place: String
    var task: String
    var folder: String
    /// Names the exact request, as in `askToStartAgent`.
    var key: String
    var call: String?
    var whereTo: HelperPlace?
    /// How many the agent says its task needs in all.
    var helpers: Int?

    var isFromBox: Bool { parent.spec.isCloud }
}

extension SessionStore {
    /// Who chooses the box of each helper.
    nonisolated(unsafe) static var boxPlacing: BoxPlacing = ProjectBoxPlacing()
    /// Agents a running box takes in Phone Mode without anyone's yes: nobody is there to give it.
    static let unaskedOnBox = 5

    /// An agent asks for a helper. On this Mac that is asked about one by one, as before. In the
    /// cloud one yes covers the whole task, up to the numbers the user sets, and `start` gets the
    /// permit it falls under.
    func askToStartHelper(_ ask: HelperStart, reply: @escaping @MainActor (ControlResponse) -> Void,
                          start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        let start = sayingWhatStays(ask, start)
        if ask.whereTo == .mac {
            guard !ask.isFromBox else { return reply(.failure("agents on a cloud box start no helpers on the user's Mac")) }
            return askUser(ask.title, ask.place + " · on this Mac\n\n" + ask.task, key: ask.key, call: ask.call,
                           declined: "the user declined to start that agent", reply: reply) { start(.local, $0) }
        }
        CloudStart.look(ask.folder, asked: ask.whereTo == .cloud || ask.isFromBox) { [self] cloud in
            guard let cloud else {
                return askToStartAgent(ask.title, place: ask.place, task: ask.task, folder: ask.folder, key: ask.key, call: ask.call,
                                       reply: reply, start: start)
            }
            startInCloud(ask, cloud, reply: reply, start: start)
        }
    }

    /// `start`, with a line in a cloud helper's reply about the work it doesn't get.
    private func sayingWhatStays(_ ask: HelperStart, _ start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void)
        -> @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void {
        { permit, respond in
            guard permit.cloud else { return start(permit, respond) }
            let line = Task.detached { [folder = ask.folder, isFromBox = ask.isFromBox] in LocalState.reply(folder: folder, isFromBox: isFromBox) }
            start(permit) { response in
                Task { @MainActor in
                    var response = response
                    if response.ok, let line = await line.value { response.text = [response.text, line].compactMap { $0 }.joined(separator: "\n") }
                    respond(response)
                }
            }
        }
    }

    private func startInCloud(_ ask: HelperStart, _ cloud: CloudStart, reply: @escaping @MainActor (ControlResponse) -> Void,
                              start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        let book = SwarmBook.shared, me = ask.parent.id
        let respond: (ControlResponse) -> Void = { response in MainActor.assumeIsolated { reply(response) } }
        let go: @MainActor (UUID) -> Void = { [self] id in
            place(cloud, under: id, for: "@\(ask.parent.label)", isFromBox: ask.isFromBox, call: ask.call, reply: reply) { start($0, respond) }
        }
        if let id = book.take(for: me, project: cloud.project) { return go(id) }
        let earlier = book.swarm(for: me, project: cloud.project)
        if isPhoneModeOn {
            if earlier == nil, mayJoinUnasked(ask, cloud) { return start(StartPermit(cloud: true, mayStartBox: false), respond) }
            return reply(.failure("starting cloud helpers costs money (a box is \(cloud.price)), so the user has to say yes, and they are "
                + "away from the Mac. Do the task yourself" + (ask.isFromBox ? "" : ", or ask Sumi to ask them")))
        }
        if ask.isFromBox, book.isRefused(cloud.project) {
            return reply(.failure("the user declined cloud helpers for this project a moment ago. Do the task yourself"))
        }
        if let refusal = cloud.refusal { return reply(.failure(refusal)) }
        let root = earlier?.root ?? me
        let suggested = ask.isFromBox ? min(ask.helpers ?? 1, SwarmTerms.mostSuggestedByBox) : ask.helpers ?? 1
        let terms = SwarmTerms(helpers: suggested, boxes: ProjectBoxPlacing.boxes(for: suggested), dollars: min(SwarmTerms.usualDollars, cloud.left ?? 0))
        let question = SwarmQuestion(root: root, title: "@\(ask.parent.label) wants to start helpers in the cloud",
                                     message: ([ask.place] + cloud.swarmNotes(earlier) + ["", ask.title + ":", ask.task]).joined(separator: "\n"),
                                     declined: "the user declined to start that agent")
        askForSwarm(question, terms, cloud, count: 1, call: ask.call) { [self] answer in
            switch answer {
            case .yes(let id): go(id)
            case .no(let refusal):
                if refusal.description == question.declined, ask.isFromBox { book.refuse(cloud.project) }
                reply(.failure(refusal.description))
            case .full(let waiting):
                var again = ask
                again.helpers = waiting
                startInCloud(again, cloud, reply: reply, start: start)
            }
        }
    }

    /// Phone Mode has always let a local agent add one to a box that runs already, which costs
    /// nothing more. A cloud agent, or a project that isn't set to Cloud, needs a yes.
    private func mayJoinUnasked(_ ask: HelperStart, _ cloud: CloudStart) -> Bool {
        guard !ask.isFromBox, cloud.boxRuns, cloud.isSetting else { return false }
        return sessions.filter { CloudRegistry.project(of: $0.id) == cloud.project && !$0.isExitedProcess }.count < Self.unaskedOnBox
    }

    // MARK: - Sumi

    /// Sumi's start of `count` agents. With `helpers`, or once a yes was given, one yes covers the
    /// batch: at the Mac with the numbers the user sets, from the phone for exactly those named.
    func permitSumiHelpers(_ request: ControlRequest, in folder: String, whereTo: HelperPlace?, count: Int,
                           completion: @escaping @MainActor (Result<StartPermit, DelegationError>) -> Void) {
        if whereTo == .mac { return completion(.success(.local)) }
        CloudStart.look(folder, asked: whereTo == .cloud) { [self] cloud in
            guard let cloud else { return completion(.success(.local)) }
            guard let me = sumi?.id else { return completion(.failure(DelegationError("Sumi isn't running"))) }
            let book = SwarmBook.shared
            let go: @MainActor (UUID) -> Void = { [self] id in
                place(cloud, under: id, count: count, for: "Sumi", call: request.call, reply: { completion(.failure(DelegationError($0.error ?? "no box"))) }) { completion(.success($0)) }
            }
            let earlier = book.swarm(for: me, project: cloud.project)
            // Naming more boxes than were allowed asks for a new yes: from the phone there is no other way to one.
            let wantsBoxes = earlier.map { min(request.boxes ?? 0, Self.boxPlacing.mostBoxes) > $0.terms.boxes } ?? false
            if !wantsBoxes, let id = book.take(count, for: me, project: cloud.project) { return go(id) }
            guard request.helpers != nil || earlier != nil || !cloud.isSetting else {
                return permitSumiStart(in: folder, userApproved: request.userApproved == true, call: request.call, completion: completion)
            }
            if let refusal = cloud.refusal { return completion(.failure(DelegationError(refusal))) }
            // Not cut to what today has left, which moves while the user answers.
            let terms = SwarmTerms(helpers: max(request.helpers ?? count, count), boxes: request.boxes ?? ProjectBoxPlacing.boxes(for: max(request.helpers ?? count, count)),
                                   dollars: request.dollars ?? SwarmTerms.usualDollars)
                .within(boxes: Self.boxPlacing.mostBoxes, dollars: cloud.limit)
            if isPhoneModeOn {
                let ask = swarmAsk(terms, cloud, earlier, folder: folder)
                if let refusal = consentRefusal(ask, userApproved: request.userApproved == true) {
                    return completion(.failure(DelegationError("nothing was started: cloud helpers cost money. " + refusal.description)))
                }
                // One yes, one batch.
                sumiConsent.forget(prefix: ask.key)
                book.open(me, project: cloud.project, terms: terms)
                guard let id = book.take(count, for: me, project: cloud.project) else {
                    return completion(.failure(DelegationError("that yes covers \(terms.words), fewer than this call starts")))
                }
                return go(id)
            }
            askSumisSwarm(terms, cloud, earlier, root: me, folder: folder, count: count, call: request.call) { answer in
                switch answer {
                case .success(let id): go(id)
                case .failure(let refusal): completion(.failure(refusal))
                }
            }
        }
    }

    private func askSumisSwarm(_ terms: SwarmTerms, _ cloud: CloudStart, _ earlier: Swarm?, root: UUID, folder: String, count: Int, call: String?,
                               then: @escaping @MainActor (Result<UUID, DelegationError>) -> Void) {
        let question = SwarmQuestion(root: root, title: "Start Sumi's helpers in the cloud?",
                                     message: (["Sumi is starting agents in \(abbreviateHome(folder))."] + cloud.swarmNotes(earlier)).joined(separator: "\n"),
                                     declined: "the user didn't want cloud helpers started, so nothing was started")
        askForSwarm(question, terms, cloud, count: count, call: call) { [self] answer in
            switch answer {
            case .yes(let id): then(.success(id))
            case .no(let refusal): then(.failure(refusal))
            case .full(let waiting):
                // The user allowed fewer than one call starts: that is their answer, not a reason to ask again.
                guard waiting > 1 || count == 1 else {
                    return then(.failure(DelegationError("the user allowed fewer helpers than the \(count) this call starts. Start fewer")))
                }
                var more = terms
                more.helpers = max(waiting, count)
                askSumisSwarm(more, cloud, SwarmBook.shared.swarm(for: root, project: cloud.project), root: root, folder: folder,
                              count: count, call: call, then: then)
            }
        }
    }

    private func swarmAsk(_ terms: SwarmTerms, _ cloud: CloudStart, _ earlier: Swarm?, folder: String) -> SumiAsk {
        let cents = Int((terms.dollars * 100).rounded())
        let sent = cloud.isSetting ? "" : " \(CloudStart.sent)"
        let before = earlier.map { " You allowed \($0.terms.words) before; this adds to it." } ?? ""
        return SumiAsk(key: "swarm|\(cloud.project)|\(terms.helpers)|\(terms.boxes)|\(cents)|", what: "\(terms.words) for \(abbreviateHome(folder))",
                       question: "Start \(terms.words) in the cloud for \(abbreviateHome(folder))? A box costs about \(cloud.price), and "
                           + "\(cloud.left.map(CloudSettings.dollars) ?? "an unknown amount") of today's \(CloudSettings.dollars(cloud.limit)) limit is left.\(before)\(sent)",
                       then: "start_agent again with helpers \(terms.helpers), boxes \(terms.boxes), dollars \(String(format: "%.2f", terms.dollars)) and user_approved true")
    }

    // MARK: - Both

    private struct SwarmQuestion {
        let root: UUID
        let title: String
        let message: String
        let declined: String
    }

    private enum SwarmAnswer {
        case yes(UUID)
        case no(DelegationError)
        /// Others that waited for the same yes took all it allows; so many still want one.
        case full(Int)
    }

    /// Puts the question with its numbers up, or joins the one that is up. Every start waiting for
    /// it takes its place under the one yes.
    private func askForSwarm(_ question: SwarmQuestion, _ terms: SwarmTerms, _ cloud: CloudStart, count: Int, call: String?,
                             then: @escaping @MainActor (SwarmAnswer) -> Void) {
        let key = "swarm|\(question.root)|\(cloud.project)"
        // One acted on is no longer on screen: whoever is left over asks anew.
        let open = agentTools.swarmOffers[key].flatMap { $0.isOpened ? nil : $0 }
        let offer = open ?? SwarmOffer(terms, mostBoxes: Self.boxPlacing.mostBoxes, mostDollars: cloud.limit)
        offer.waiting += count
        agentTools.swarmOffers[key] = offer
        // Read by the window while it builds the question (MainWindowController).
        agentTools.swarmBeingAsked = offer
        askUserForEach(question.title, question.message, key: key, call: call, declined: question.declined) { [self] refusal in
            offer.waiting -= count
            if offer.waiting <= 0, agentTools.swarmOffers[key] === offer { agentTools.swarmOffers[key] = nil }
            if let refusal { return then(.no(refusal)) }
            let book = SwarmBook.shared
            if !offer.isOpened {
                offer.isOpened = true
                book.open(question.root, project: cloud.project, terms: offer.terms.within(boxes: offer.mostBoxes, dollars: offer.mostDollars))
            }
            guard let id = book.take(count, for: question.root, project: cloud.project) else { return then(.full(offer.waiting + count)) }
            then(.yes(id))
        }
        agentTools.swarmBeingAsked = nil
    }

    /// The box the helper goes to, just before it starts. When those the user allowed are full, they
    /// are asked for one more.
    private func place(_ cloud: CloudStart, under id: UUID, count: Int = 1, for who: String, isFromBox: Bool = false, call: String?,
                       reply: @escaping @MainActor (ControlResponse) -> Void, then: @escaping @MainActor (StartPermit) -> Void) {
        let project = CloudProject(root: cloud.root, name: (cloud.root as NSString).lastPathComponent), book = SwarmBook.shared
        // The yes may have ended while a question was up: nothing starts under one that is over.
        guard let boxes = book.swarms.first(where: { $0.id == id && !$0.isClosed })?.terms.boxes else {
            return reply(.failure("the user's yes for these helpers is over. start_agent again asks them anew"))
        }
        // One call that starts several has one permit: each finds its box as it starts.
        guard count == 1 else { return then(StartPermit(cloud: true, mayStartBox: true, swarm: id, boxes: boxes)) }
        let refuse: @MainActor (String) -> Void = { why in
            book.giveBack(id)
            reply(.failure(why))
        }
        Task { @MainActor in
            switch await Self.boxPlacing.place(project, wanting: 1, atMost: boxes) {
            case .refused(let why): refuse(why)
            case .box(let slot): then(StartPermit(cloud: true, mayStartBox: true, swarm: id, box: slot.key))
            case .full(let count, let why):
                guard !isPhoneModeOn, !(isFromBox && book.isRefused(cloud.project)) else { return refuse(why) }
                askForBox(cloud, beside: count, under: id, for: who, call: call) { [self] refusal in
                    if let refusal {
                        if refusal.description == Self.noOtherBox, isFromBox { book.refuse(cloud.project) }
                        return refuse(refusal.description)
                    }
                    book.allow(boxes: count + 1, id)
                    place(cloud, under: id, for: who, isFromBox: isFromBox, call: call, reply: reply, then: then)
                }
            }
        }
    }

    private static let noOtherBox = "the boxes the user allowed are full, and they didn't want another. Close a helper that is done, then start the next"

    /// Helpers waiting for the same box share one question.
    private func askForBox(_ cloud: CloudStart, beside count: Int, under id: UUID, for who: String, call: String?,
                           then: @escaping @MainActor (DelegationError?) -> Void) {
        let full = count == 1 ? "The box you allowed is full." : "The \(count) boxes you allowed are full."
        let left = cloud.left.map { "\(CloudSettings.dollars($0)) of today's \(CloudSettings.dollars(cloud.limit)) limit is left." }
            ?? "Tako can't read what boxes have cost today, so no box can start until that is fixed."
        askUserForEach("Another cloud box for \(who)'s helpers?",
                       "\(full) Another costs about \(cloud.price). \(left) The helpers and dollars you allowed for this task stay as they are.",
                       key: "swarm-box|\(id)|\(count)", call: call, declined: Self.noOtherBox, then: then)
    }

    /// Ends the yeses whose task is over. Called with every process poll; without one it does nothing.
    func settleSwarms() {
        guard !SwarmBook.shared.swarms.isEmpty else { return }
        SwarmBook.shared.settle { id in
            guard let agent = sessions.first(where: { $0.id == id }) else { return mayComeBack(id) ? true : nil }
            switch agent.state {
            case .exited: return nil
            case .starting, .working, .needsInput: return true
            case .idle, .failed, .running:
                return agent.turnLog.running || !agent.turnLog.isQuiet || !agent.queue.isEmpty || !agent.runningSubagents.isEmpty
            }
        }
    }
}

extension CloudStart {
    /// Said when the project isn't set to Cloud, so this may be the first the user hears of it.
    static var sent: String {
        "The box clones the project from GitHub, and gets the env files you agreed to for it"
            + (CloudSettings.sendsSetup ? " and your own agent setup (CLAUDE.md, skills)" : "")
            + ". Each agent there gets its account's sign-in, if you let boxes have that one"
            + (CloudSettings.sharesGitHub ? ", and your GitHub sign-in." : ".")
    }

    /// Whether Tako has a boat key, asked without reading it. Tests answer for themselves.
    nonisolated(unsafe) static var hasKey: @Sendable () -> Bool = { Vault.hasBoatKey() }

    /// Why no helper can start in the cloud at all, before the user is asked anything.
    @MainActor
    var refusal: String? {
        guard let left else { return "Tako can't read what boxes have cost today, so no box can start until that is fixed (ht doctor says more)" }
        guard left >= SwarmTerms.leastDollars else {
            return "today's limit for cloud boxes (\(CloudSettings.dollars(limit))) is used up. It starts again at midnight, and the user can raise it"
        }
        return isSetUp ? nil : "cloud isn't set up on this Mac. The user can do that in Settings › Cloud; until then use where mac"
    }

    /// For the question: the price, what the numbers mean, and what a yes adds to.
    func swarmNotes(_ earlier: Swarm?) -> [String] {
        var lines = [note]
        if !isSetting { lines.append(Self.sent) }
        lines.append("One yes covers this task, today, up to the numbers you set. Past them you are asked again, and once the dollars are spent "
            + "the project's box stops, whoever works on it. Its files are kept.")
        if let earlier { lines.append("You allowed \(earlier.terms.words) before; this adds to it.") }
        return lines
    }
}
