import Foundation

/// Secrets for cloud boxes. They live in the Mac's Keychain (or come from `gh`) and reach a box
/// only as per-command env over HTTPS; nothing here logs or writes them anywhere else.
enum Vault {
    static let boatService = "tako-boat-api-key"
    static let claudeTokenService = "tako-claude-oauth-token"

    /// Read once per run: every Keychain read can raise the "allow access" dialog until the user
    /// picks Always Allow, and boxes are polled every few seconds while they start.
    static func boatAPIKey() -> String? { cached(boatService) }
    static func claudeOAuthToken() -> String? { cached(claudeTokenService) }
    /// Any other, by its service: each Claude account has a token of its own (CloudSignIns).
    static func read(_ service: String) -> String? { cached(service) }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String] = [:]
    /// Counts saves and removals, so a slow read that began before one can't bring the old value back.
    nonisolated(unsafe) private static var changes = 0
    nonisolated(unsafe) private static var store: SecretStore = TestHost.isActive ? MemorySecretStore() : KeychainSecretStore()

    /// Another place for secrets, with nothing remembered from the last one. For tests.
    static func use(_ other: SecretStore) {
        lock.withLock { store = other; cache = [:]; changes += 1 }
    }

    private static func cached(_ service: String) -> String? {
        let (known, store, seen) = lock.withLock { (cache[service], self.store, changes) }
        if let known { return known }
        guard let value = store.read(service) else { return nil }
        lock.withLock { if changes == seen { cache[service] = value } }
        return value
    }

    /// Whether a boat key is stored, without reading it: this never raises the "allow access"
    /// dialog. Still a Keychain call, so off the main thread.
    static func hasBoatKey() -> Bool { has(boatService) }

    static func has(_ service: String) -> Bool { lock.withLock { store }.has(service) }

    /// Saves and removals count from the next request on: the remembered value goes with them.
    static func save(_ value: String, service: String) throws {
        forget(service)
        try lock.withLock { store }.save(value, service: service)
        // Remembered, not read back: that read could raise the dialog for what was just typed.
        lock.withLock { cache[service] = value; changes += 1 }
    }

    static func remove(_ service: String) throws {
        defer { forget(service) }
        try lock.withLock { store }.remove(service)
    }

    private static func forget(_ service: String) {
        lock.withLock { cache[service] = nil; changes += 1 }
    }

    /// The GitHub CLI on this Mac, if it is installed where it usually is.
    static var githubCLI: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The Mac's GitHub CLI token, for cloning private repos and pushing from the box.
    static func githubToken() -> String? {
        guard let gh = githubCLI else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["auth", "token"]
        // Long enough to answer the Keychain's question, should gh's token raise one.
        guard let result = try? ChildProcess.run(process, timeout: 60), result.succeeded else { return nil }
        let token = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Tokens are passed into shell env files on the box; anything outside the token alphabet
    /// is refused rather than quoted, so a value can never become shell syntax.
    static func isPlainToken(_ value: String) -> Bool {
        // `$` alone would let a last line break through.
        value.range(of: "\\A[A-Za-z0-9._~+/=:-]+\\z", options: .regularExpression) != nil
    }
}
