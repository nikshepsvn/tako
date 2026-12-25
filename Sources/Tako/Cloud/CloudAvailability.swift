import Foundation
import Network

/// Whether cloud can be used on this Mac: a boat key is in the Keychain, and there is an SSH key
/// to reach a box with. Looked up when the New Terminal sheet, the Run menu or Settings opens and
/// after every change there, off the main thread and without reading the key, so it never prompts.
/// Until the answer is yes, cloud controls lead to Settings › Cloud instead of starting anything.
@MainActor
final class CloudAvailability: ObservableObject {
    static let shared = CloudAvailability()

    @Published private(set) var hasKey = false
    @Published private(set) var isReady = false
    /// It has been looked up at least once: before that, "not set up" would be a guess.
    @Published private(set) var isKnown = false
    private let lookup: @Sendable () -> Bool
    private let sshKey: @Sendable () -> Bool
    private var asked = 0
    private var monitor: NWPathMonitor?
    @Published private(set) var online = false
    var canMove: Bool { isReady && online }

    func watchConnection() {
        guard monitor == nil else { return }
        let path = NWPathMonitor()
        monitor = path
        path.pathUpdateHandler = { [weak self] update in
            let connected = update.status == .satisfied
            Task { @MainActor in
                self?.online = connected
                if connected { await self?.refresh() }
            }
        }
        path.start(queue: .main)
    }

    init(lookup: @escaping @Sendable () -> Bool = { Vault.hasBoatKey() },
         sshKey: @escaping @Sendable () -> Bool = { BoxSSHKey().state == .ready }) {
        self.lookup = lookup
        self.sshKey = sshKey
    }

    func refresh() async {
        let lookup = lookup, sshKey = sshKey
        asked += 1
        let ask = asked
        let (key, ssh) = await Task.detached { (lookup(), sshKey()) }.value
        // Overtaken by a later look, which may have seen a key saved or removed since.
        guard ask == asked else { return }
        if hasKey != key { hasKey = key }
        if isReady != (key && ssh) { isReady = key && ssh }
        if !isKnown { isKnown = true }
    }
}
