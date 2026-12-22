import Foundation

/// The model and effort `ht new` and start_agent may name for the agent they start. They only
/// ever apply to that new agent, and its permission mode is never touched here.
extension ControlHandler {
    /// Goes on with `spec` on the model and effort asked for, and their names for the user's
    /// confirmation (nil when none was asked for), or replies with why they can't be used.
    func withModel(_ request: ControlRequest, for spec: LaunchSpec, reply: @escaping ControlServer.Reply,
                   start: @escaping @MainActor (LaunchSpec, String?) -> Void) {
        guard request.model != nil || request.effort != nil else { return start(spec, nil) }
        guard spec.kind.isAgent else { return reply(.failure("a \(spec.kind.displayName) has no model or effort")) }
        Task { @MainActor in
            let catalog = await Self.catalog(for: spec)
            switch catalog.check(model: request.model, effort: request.effort, current: spec.options?.model) {
            case .failure(let refusal):
                reply(.failure(refusal.description))
            case .success(let choice):
                var spec = spec
                spec.options = AgentOptions.adding(choice, to: spec.options)
                start(spec, AgentOptions(model: choice.model, effort: choice.effort).summary)
            }
        }
    }

    /// The list of the account `spec` will start on, or its box's.
    private static func catalog(for spec: LaunchSpec) async -> ModelCatalog {
        let (folder, kind) = (spec.cwd, spec.kind)
        let (cloud, project) = await Task.detached {
            (CloudSettings.isCloud(folder: folder), ProjectAccounts.account(folder: folder, kind: kind))
        }.value
        if spec.cloud ?? cloud { return .cloud(kind) }
        let id = AccountStore.shared.startingID(chosen: spec.account, project: project, kind: kind)
        return await ModelCatalogStore.shared.catalog(for: AccountStore.shared.given(id, kind: kind))
    }
}
