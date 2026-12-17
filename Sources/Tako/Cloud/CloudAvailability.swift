import Foundation

/// Whether cloud can be used on this Mac: a boat key is in the Keychain. Looked up only when the
/// New Terminal sheet or the Run menu opens, off the main thread and without reading the key, so
/// it never prompts; cloud controls stay hidden until the answer is yes.
@MainActor
final class CloudAvailability: ObservableObject {
    static let shared = CloudAvailability()

    @Published private(set) var hasKey = false
    private let lookup: @Sendable () -> Bool

    init(lookup: @escaping @Sendable () -> Bool = { Vault.hasBoatKey() }) {
        self.lookup = lookup
    }

    func refresh() async {
        let lookup = lookup
        let found = await Task.detached { lookup() }.value
        if hasKey != found { hasKey = found }
    }
}
