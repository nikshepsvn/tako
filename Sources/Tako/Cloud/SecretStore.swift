import Foundation
import Security

/// Where Tako keeps the keys and tokens cloud boxes need, by service name. A protocol so tests
/// (and the test host, whatever a test forgets) never reach the user's Keychain.
protocol SecretStore: Sendable {
    func read(_ service: String) -> String?
    /// Whether one is stored, without reading it.
    func has(_ service: String) -> Bool
    func save(_ value: String, service: String) throws
    /// Removing what isn't there is no error.
    func remove(_ service: String) throws
}

/// What the Keychain answered. Never carries the secret.
struct SecretStoreError: Error, Equatable, CustomStringConvertible {
    var description: String

    init(_ description: String) { self.description = description }

    init(status: OSStatus, doing what: String) {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
        description = "The Keychain didn't \(what): \(reason)"
    }
}

/// Generic passwords stored for this user, the same items as
/// `security add-generic-password -s tako-boat-api-key -a $USER -w` makes.
struct KeychainSecretStore: SecretStore {
    private func query(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: NSUserName()]
    }

    func read(_ service: String) -> String? {
        var lookup = query(service)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Asking for attributes alone never raises the "allow access" dialog. Still a Keychain call,
    /// so off the main thread.
    func has(_ service: String) -> Bool {
        var lookup = query(service)
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess
    }

    func save(_ value: String, service: String) throws {
        let data = Data(value.utf8)
        var status = SecItemUpdate(query(service) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(service)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = service
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError(status: status, doing: "save it") }
    }

    func remove(_ service: String) throws {
        let status = SecItemDelete(query(service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError(status: status, doing: "remove it") }
    }
}

/// Secrets in memory only: what the test host uses in place of the Keychain.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]
    private var _reads = 0
    /// Thrown by the next save or remove, once.
    private var failure: SecretStoreError?

    init(_ values: [String: String] = [:]) { self.values = values }

    /// How often a value itself was read, which on a real Keychain may ask the user.
    var reads: Int { lock.withLock { _reads } }
    func failNext(_ error: SecretStoreError) { lock.withLock { failure = error } }

    private func failIfAsked() throws {
        if let failure { self.failure = nil; throw failure }
    }

    func read(_ service: String) -> String? { lock.withLock { _reads += 1; return values[service] } }
    func has(_ service: String) -> Bool { lock.withLock { values[service] != nil } }
    func save(_ value: String, service: String) throws { try lock.withLock { try failIfAsked(); values[service] = value } }
    func remove(_ service: String) throws { try lock.withLock { try failIfAsked(); values[service] = nil } }
}
