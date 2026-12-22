import Foundation
import Security

/// Secrets for cloud boxes. They live in the Mac's Keychain (or come from `gh`) and reach a box
/// only as per-command env over HTTPS; nothing here logs or writes them.
enum Vault {
    static let boatService = "tako-boat-api-key"
    static let claudeTokenService = "tako-claude-oauth-token"

    /// Read once per run: every Keychain read can raise the "allow access" dialog until the user
    /// picks Always Allow, and boxes are polled every few seconds while they start.
    static func boatAPIKey() -> String? { cached(boatService) }
    static func claudeOAuthToken() -> String? { cached(claudeTokenService) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]

    private static func cached(_ service: String) -> String? {
        if let value = lock.withLock({ cache[service] }) { return value }
        guard let value = genericPassword(service: service) else { return nil }
        lock.withLock { cache[service] = value }
        return value
    }

    /// A generic password stored for this user, e.g. with
    /// `security add-generic-password -s tako-boat-api-key -a $USER -w`.
    static func genericPassword(service: String, account: String = NSUserName()) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Whether a boat key is stored, without reading it: asking for attributes alone never raises
    /// the "allow access" dialog. Still a Keychain call, so off the main thread.
    static func hasBoatKey() -> Bool { has(boatService) }

    static func has(_ service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: NSUserName(),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    /// The Mac's GitHub CLI token, for cloning private repos and pushing from the box.
    static func githubToken() -> String? {
        let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        guard let gh = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["auth", "token"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Tokens are passed into shell env files on the box; anything outside the token alphabet
    /// is refused rather than quoted, so a value can never become shell syntax.
    static func isPlainToken(_ value: String) -> Bool {
        !value.isEmpty && value.range(of: "^[A-Za-z0-9._~+/=:-]+$", options: .regularExpression) != nil
    }
}
