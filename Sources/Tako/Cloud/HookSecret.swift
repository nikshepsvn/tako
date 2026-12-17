import CryptoKit
import Foundation
import Security

/// Where a hook-token secret is kept between launches.
protocol HookSecretStore {
    func read() -> Data?
    /// False when the item couldn't be added (another Tako added it first, or no Keychain).
    func add(_ data: Data) -> Bool
}

/// The secret HookServer derives session tokens from. It is created once and kept in the
/// Keychain, so an agent left running on a cloud box keeps a valid token across a Tako restart
/// (a token is fixed in the agent's environment when it starts). One per Tako home folder, so
/// a test copy on its own HT_HOME never shares tokens with the real one.
enum HookSecret {
    static let service = "tako-hook-secret"

    static func load(store: HookSecretStore = KeychainHookSecretStore()) -> SymmetricKey {
        if let data = store.read(), !data.isEmpty { return SymmetricKey(data: data) }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        if store.add(fresh) { return SymmetricKey(data: fresh) }
        // Lost a race with another copy of Tako: use the one it stored.
        if let data = store.read(), !data.isEmpty { return SymmetricKey(data: data) }
        NSLog("Tako: the hook secret couldn't be kept in the Keychain; cloud agents need a restart after Tako restarts")
        return SymmetricKey(data: fresh)
    }
}

struct KeychainHookSecretStore: HookSecretStore {
    var account: String = ControlPaths.supportDirectory.path

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: HookSecret.service,
         kSecAttrAccount as String: account]
    }

    func read() -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func add(_ data: Data) -> Bool {
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Tako hook secret"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
