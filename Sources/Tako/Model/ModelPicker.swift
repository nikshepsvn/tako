import Foundation

/// What a model menu shows and picks, for each agent CLI in one folder: the lists, what "Default"
/// stands for, and the choice, which starts as the last one made for that project. Views only draw it.
@MainActor
final class ModelPicker: ObservableObject {
    /// What the lists depend on; a change in it loads them again.
    struct Place: Equatable {
        var folder: String
        var kinds: [SessionKind]
        /// The accounts chosen in the view; others start on their project's or the preferred one.
        var accounts: [SessionKind: String] = [:]
        /// Nil: as the project is set.
        var cloud: Bool?
    }

    @Published private(set) var choices: [SessionKind: ModelChoice] = [:]
    /// Nil until read.
    @Published private(set) var catalogs: [SessionKind: ModelCatalog] = [:]
    @Published private(set) var defaults: [SessionKind: CLIDefault] = [:]
    /// Picked here and not yet remembered: only these are saved, and a change of folder keeps them.
    private var picked: Set<SessionKind> = []
    private var loads = 0
    private let store: ModelCatalogStore

    init(store: ModelCatalogStore? = nil) { self.store = store ?? .shared }

    func choice(_ kind: SessionKind) -> ModelChoice { choices[kind] ?? ModelChoice() }

    func choose(_ choice: ModelChoice, for kind: SessionKind) {
        choices[kind] = choice
        picked.insert(kind)
    }

    func chooseModel(_ name: String?, for kind: SessionKind) {
        let catalog = catalogs[kind] ?? ModelCatalog(kind: kind)
        choose(catalog.moving(choice(kind), to: name, fallback: defaults[kind] ?? CLIDefault()), for: kind)
    }

    func chooseEffort(_ effort: ReasoningEffort?, for kind: SessionKind) {
        choose(ModelChoice(model: choice(kind).model, effort: effort), for: kind)
    }

    /// The agents that start now take these; what was picked is remembered for the project.
    func used(for kinds: [SessionKind], in folder: String) {
        let fresh = Set(kinds).intersection(picked)
        guard !fresh.isEmpty else { return }
        picked.subtract(fresh)
        let chosen = fresh.map { ($0, choice($0)) }
        Task {
            let project = await Task.detached { ModelMemory.project(of: folder) }.value
            for (kind, choice) in chosen { ModelMemory.remember(choice, project: project, kind: kind) }
        }
    }

    // MARK: - Loading

    func load(_ place: Place) async {
        loads += 1
        let load = loads
        let folder = place.folder
        let (project, cloud, accounts) = await Task.detached {
            (ModelMemory.project(of: folder), CloudSettings.isCloud(folder: folder), ProjectAccounts.accounts(folder: folder))
        }.value
        guard load == loads else { return }
        let remembered = ModelMemory.choices(project: project)
        for kind in SessionKind.allCases where kind.isAgent && !picked.contains(kind) { choices[kind] = remembered[kind] }
        let runsInCloud = place.cloud ?? cloud
        let starting = Set(place.kinds).filter(\.isAgent).map { kind in
            AccountStore.shared.given(AccountStore.shared.startingID(chosen: place.accounts[kind], project: accounts[kind], kind: kind), kind: kind)
        }
        // Side by side: agy's list can take many seconds, and the others shouldn't wait on it.
        await withTaskGroup(of: Void.self) { group in
            for account in starting {
                group.addTask { await self.load(account, folder: folder, cloud: runsInCloud, load: load) }
            }
        }
    }

    private func load(_ account: AgentAccount, folder: String, cloud: Bool, load: Int) async {
        let kind = account.kind
        guard !cloud else {
            catalogs[kind] = ModelCatalog.cloud(kind)
            defaults[kind] = CLIDefault()
            return
        }
        catalogs[kind] = store.known(account)
        let fallback = await Task.detached { CLIDefault.read(account, folder: folder) }.value
        guard load == loads else { return }
        defaults[kind] = fallback
        let catalog = await store.catalog(for: account)
        guard load == loads else { return }
        catalogs[kind] = catalog
    }

    // MARK: - Words

    /// "Default (Opus)", or "Default" where what it stands for isn't known.
    func defaultModelTitle(_ kind: SessionKind) -> String {
        Self.naming("Default", defaults[kind]?.modelTitle(in: catalogs[kind]))
    }

    func defaultEffortTitle(_ kind: SessionKind) -> String {
        Self.naming("Default", defaults[kind]?.effort(on: choice(kind).model, in: catalogs[kind])?.title)
    }

    private static func naming(_ word: String, _ meaning: String?) -> String { meaning.map { "\(word) (\($0))" } ?? word }

    func modelTitle(_ kind: SessionKind) -> String {
        guard let name = choice(kind).model else { return defaultModelTitle(kind) }
        return catalogs[kind]?.title(name) ?? AgentOptions.modelTitle(name)
    }

    /// "Fable · High effort": the menu's label.
    func summary(_ kind: SessionKind) -> String {
        [modelTitle(kind), choice(kind).effort.map { "\($0.title) effort" }].compactMap { $0 }.joined(separator: " · ")
    }

    func efforts(_ kind: SessionKind) -> [ReasoningEffort] {
        catalogs[kind]?.efforts(for: choice(kind).model, fallback: defaults[kind] ?? CLIDefault()) ?? []
    }
}
