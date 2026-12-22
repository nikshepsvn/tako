import Foundation

/// What must not travel to a box unasked. Stricter about shape than `SecretScan`, which reads
/// messages: this reads source code, where "token: String" is no secret and a file wrongly held
/// back leaves the agent with code that doesn't build.
enum CarrySecrets {
    /// Why a file's name alone keeps it here, or nil.
    static func name(_ path: String) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if EnvFiles.isEnvName(name) { return "env file" }
        let isKey = matches(name, #"^id_(rsa|dsa|ecdsa|ed25519)(_sk)?$|\.(pem|key|p8|p12|pfx|jks|keystore|kdbx|ppk|asc|gpg|mobileprovision)$"#)
        if isKey { return "key file" }
        let isCredential = matches(name, #"^(\.netrc|\.pgpass|\.pypirc|\.git-credentials|\.htpasswd|auth\.json|\.credentials\.json|application_default_credentials\.json)$"#)
            || matches(name, #"^(credentials?|secrets?)(\.(json|ya?ml|toml|ini|csv|txt|xml|properties|plist))?$"#)
            || matches(name, #"^(service[-_]?account|client[-_]secret).*\.json$|\.(tfstate|tfvars)(\.backup)?$"#)
        return isCredential ? "credentials file" : nil
    }

    private static let shapes: [(what: String, pattern: NSRegularExpression)] = [
        ("a private key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("an API key", #"\bsk-[A-Za-z0-9_-]{24,}|\b[rs]k_live_[A-Za-z0-9]{16,}|\bwhsec_[A-Za-z0-9+/]{24,}|\bhf_[A-Za-z0-9]{30,}|\bSG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#),
        ("a GitHub or GitLab token", #"\bgh[pousr]_[A-Za-z0-9]{30,}|\bgithub_pat_[A-Za-z0-9_]{40,}|\bglpat-[A-Za-z0-9_-]{20,}"#),
        ("an npm token", #"\bnpm_[A-Za-z0-9]{36}"#),
        ("an AWS access key", #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#),
        ("a Slack token", #"\bxox[abeposr]-[A-Za-z0-9-]{20,}"#),
        ("a Google API key", #"\bAIza[0-9A-Za-z_-]{35}"#),
        ("a password in a URL", #"\b[a-z][a-z0-9+.-]*://[^\s/:@"'<>{}$]+:(?!pass(word)?@|postgres@|secret@|x+@)[^\s/@"'<>{}$]{6,}@(?!localhost|127\.0\.0\.1|example\.)[A-Za-z0-9]"#),
        // A literal long enough to be a real one, with digits in it: not a variable's name.
        ("a password or token", #"(?i)(secret|passwo?r?d|token|api[_-]?key)["']?\s*[:=]\s*["']?(?=[A-Za-z0-9+/_-]*[A-Za-z])(?=(?:[A-Za-z+/_-]*[0-9]){4})[A-Za-z0-9+/_-]{24,}=*"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    /// The secret-looking pieces of `data`, each with what it looks like. For comparing in memory
    /// only: callers name the kind, never the piece.
    static func pieces(in data: Data) -> [String: String] {
        guard !data.isEmpty else { return [:] }
        let text = String(decoding: data, as: UTF8.self)
        let whole = NSRange(text.startIndex..., in: text)
        var found: [String: String] = [:]
        for shape in shapes {
            for match in shape.pattern.matches(in: text, range: whole) {
                if let range = Range(match.range, in: text) { found[String(text[range])] = shape.what }
            }
        }
        return found
    }

    /// What kind of secret `new` holds that `old`, which GitHub already has, doesn't; or nil.
    static func added(_ new: Data, since old: Data? = nil) -> String? {
        let found = pieces(in: new)
        guard !found.isEmpty else { return nil }
        let known = old.map { pieces(in: $0) } ?? [:]
        return found.filter { known[$0.key] == nil }.values.min()
    }

    // MARK: - Folders

    /// Under the home folder: where programs keep sign-ins. A link into one is never followed.
    private static let credentialFolders = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config/gcloud", ".config/gh", ".config/op", ".config/ascii",
        ".password-store", ".tako", ".hyperterm", ".cloudflared", ".railway", ".fly", ".npm", "Library",
    ]

    /// Whether `path` (with its links resolved) is, holds, or lies in a folder of credentials.
    static func isCredentialPlace(_ path: String, home: String) -> Bool {
        let home = CloudTransport.realPath(home)
        let places = credentialFolders.map { home + "/" + $0 } + ["/etc", "/private/etc", "/Library", "/System", "/private/var/db"]
        return places.contains { place in
            let place = CloudTransport.realPath(place)
            return path == place || path.hasPrefix(place + "/") || place.hasPrefix(path == "/" ? "/" : path + "/")
        }
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }
}

/// Something that stays on this Mac, and why.
struct LeftOut: Equatable, Sendable {
    var path: String
    var why: String

    /// "a.pem (key file), big.bin (over 5 MB) and 3 more", for a line in a pane.
    static func list(_ items: [LeftOut], limit: Int = 8) -> String {
        let named = items.prefix(limit).map { "\($0.path) (\($0.why))" }.joined(separator: ", ")
        return items.count > limit ? "\(named) and \(items.count - limit) more" : named
    }
}
