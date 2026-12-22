import Foundation

/// The lists read so far, by account, so menus open with one at once. Reading happens off the
/// main thread; two askers share one read.
@MainActor
final class ModelCatalogStore {
    static let shared = ModelCatalogStore()

    private var catalogs: [String: (catalog: ModelCatalog, readAt: Date)] = [:]
    private var reading: [String: Task<ModelCatalog, Never>] = [:]
    private let read: @Sendable (AgentAccount) -> ModelCatalog

    init(read: @escaping @Sendable (AgentAccount) -> ModelCatalog = { ModelCatalog.read($0) }) { self.read = read }

    /// Codex's list is a file, read again each minute; agy's takes a slow call.
    private static func lifetime(_ kind: SessionKind) -> TimeInterval { kind == .agy ? 6 * 3600 : 60 }

    /// The last list read, however old.
    func known(_ account: AgentAccount) -> ModelCatalog? {
        account.kind == .claude ? .claude : catalogs[account.key]?.catalog
    }

    func catalog(for account: AgentAccount, now: Date = Date()) async -> ModelCatalog {
        if account.kind == .claude { return .claude }
        // A list that couldn't be read is asked for again each time.
        if let last = catalogs[account.key], last.catalog.problem == nil,
           now.timeIntervalSince(last.readAt) < Self.lifetime(account.kind) { return last.catalog }
        if let under = reading[account.key] { return await under.value }
        let read = self.read
        let task = Task.detached(priority: .userInitiated) { read(account) }
        reading[account.key] = task
        let catalog = await task.value
        reading[account.key] = nil
        catalogs[account.key] = (catalog, now)
        return catalog
    }

    /// The CLI's own title for a model, when a list naming it has been read.
    func title(_ name: String, kind: SessionKind) -> String? {
        catalogs.values.lazy.filter { $0.catalog.kind == kind }.compactMap { $0.catalog.model(name)?.title }.first
    }
}
