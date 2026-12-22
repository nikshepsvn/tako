import Foundation

/// Stands before ControlHandler on the control socket and keeps Chrome helpers out of every other
/// process's reach. Agents and Sumi can't see, read, type to or answer one. The user's own
/// terminals can list, focus and close it, and no more: on the socket any process outside Tako
/// counts as the user, and that isn't enough to say yes to something in their Chrome.
@MainActor
struct ChromeHelperGate {
    let store: SessionStore
    let caller: CallerIdentity

    func pass(_ request: ControlRequest, reply: @escaping ControlServer.Reply,
              to next: (ControlRequest, @escaping ControlServer.Reply) -> Void) {
        let helpers = store.sessions.filter(\.isChromeHelper)
        guard !helpers.isEmpty else { return next(request, reply) }
        if let refusal = refusal(request) { return reply(.failure(refusal)) }
        guard !isUser else { return next(request, reply) }
        let hidden = Set(helpers.map(\.id.uuidString))
        next(request) { response in
            var response = response
            response.sessions = response.sessions?.filter { !hidden.contains($0.id) }
            reply(response)
        }
    }

    private var isUser: Bool { ControlHandler(store: store, caller: caller).isUser }

    func refusal(_ request: ControlRequest) -> String? {
        // The helper itself has no shell; only its CLI's hooks speak for it.
        if case .session(let id) = caller, store.session(forEnvironmentID: id)?.isChromeHelper == true {
            return [.hook, .permission, .statusline].contains(request.cmd) ? nil : "not available to a Chrome helper"
        }
        let names = [request.target].compactMap { $0 } + (request.targets ?? []) + (request.tiles.map(Self.leaves) ?? [])
        guard let name = names.first(where: { store.find($0)?.isChromeHelper == true }) else { return nil }
        if isUser {
            if [.list, .focus, .close].contains(request.cmd) { return nil }
            return "that is a Chrome helper: only you can answer it or type to it, in Tako itself"
        }
        return "no terminal named @\(normalizeLabel(name))"
    }

    private static func leaves(_ tile: TileSpec) -> [String] {
        [tile.terminal].compactMap { $0 } + (tile.children ?? []).flatMap(leaves)
    }
}
