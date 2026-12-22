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

    /// One look of a secret. Whole files are read for these, minified and generated ones too, so the
    /// time must grow with the file and no faster: a pattern starts at something a file has few of,
    /// and two starts never read the same run of characters. Runs are "{24}[...]*", not "{24,}",
    /// for which the matcher remembers each character and gives up, finding nothing more in the
    /// file, after about a million.
    private struct Shape {
        var what: String
        /// A match holds one of these; most files hold none, and looking for them is much faster.
        var signs: [String]
        var pattern: NSRegularExpression

        init(_ what: String, _ signs: [String], _ pattern: String) {
            (self.what, self.signs) = (what, signs)
            self.pattern = try! NSRegularExpression(pattern: pattern)
        }

        func mayBe(in data: Data) -> Bool {
            signs.isEmpty || data.withUnsafeBytes { bytes in
                signs.contains { memmem(bytes.baseAddress!, bytes.count, $0, $0.utf8.count) != nil }
            }
        }
    }

    private static let shapes = [
        // With the start of the key itself: the first line is the same for every key.
        Shape("a private key", ["PRIVATE KEY-----"], #"-----BEGIN [A-Z ]*PRIVATE KEY-----[^-]{0,300}"#),
        Shape("an API key", ["sk-", "k_live_", "whsec_", "hf_", "SG."],
              #"\bsk-[A-Za-z0-9_-]{24}[A-Za-z0-9_-]*|\b[rs]k_live_[A-Za-z0-9]{16}[A-Za-z0-9]*|\bwhsec_[A-Za-z0-9+/]{24}[A-Za-z0-9+/]*"#
                + #"|\bhf_[A-Za-z0-9]{30}[A-Za-z0-9]*|\bSG\.[A-Za-z0-9_-]{16}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{16}[A-Za-z0-9_-]*"#),
        Shape("a GitHub or GitLab token", [],
              #"\bgh[pousr]_[A-Za-z0-9]{30}[A-Za-z0-9]*|\bgithub_pat_[A-Za-z0-9_]{40}[A-Za-z0-9_]*|\bglpat-[A-Za-z0-9_-]{20}[A-Za-z0-9_-]*"#),
        Shape("an npm token", ["npm_"], #"\bnpm_[A-Za-z0-9]{36}"#),
        Shape("an AWS access key", ["AKIA", "ASIA"], #"\b(AKIA|ASIA)[0-9A-Z]{16}\b"#),
        Shape("a Slack token", ["xox"], #"\bxox[abeposr]-[A-Za-z0-9-]{20}[A-Za-z0-9-]*"#),
        Shape("a Google API key", ["AIza"], #"\bAIza[0-9A-Za-z_-]{35}"#),
        // From "://" on: whatever scheme comes before it, this is a password.
        Shape("a password in a URL", ["://"],
              #"://[^\s/:@"'<>{}$]+:(?!pass(word)?@|postgres@|secret@|x+@)[^\s/@"'<>{}$]{6}[^\s/@"'<>{}$]*@(?!localhost|127\.0\.0\.1|example\.)[A-Za-z0-9]"#),
    ]

    /// `secret = "..."`, `"api_key": "..."`: found from the sign between them, with the value ahead
    /// of it, then the name before it. The value is a literal long enough to be a real one, with
    /// digits in it: not a variable's name.
    private static let values = Shape("a password or token", [],
        #"[:=](?=\s*["']?(?=[A-Za-z0-9+/_-]*[A-Za-z])(?=(?:[A-Za-z+/_-]*[0-9]){4})([A-Za-z0-9+/_-]{24}[A-Za-z0-9+/_-]*=*))"#)
    private static let valueName = try! NSRegularExpression(pattern: #"(?i)(secret|passwo?r?d|token|api[_-]?key)["']?$"#)
    /// The longest name and a quote.
    private static let valueNameLength = 9

    /// The secret-looking pieces of `data`, each with what it looks like. For comparing in memory
    /// only: callers name the kind, never the piece.
    static func pieces(in data: Data) -> [String: String] {
        guard !data.isEmpty else { return [:] }
        // What the matcher makes on the way is gone before the next file.
        return autoreleasepool {
            let text = String(decoding: data, as: UTF8.self) as NSString
            let whole = NSRange(location: 0, length: text.length)
            var found: [String: String] = [:]
            for shape in shapes where shape.mayBe(in: data) {
                for match in shape.pattern.matches(in: text as String, range: whole) { found[text.substring(with: match.range)] = shape.what }
            }
            for match in values.pattern.matches(in: text as String, range: whole) {
                guard let start = nameStart(before: match.range.location, in: text) else { continue }
                found[text.substring(with: NSRange(location: start, length: NSMaxRange(match.range(at: 1)) - start))] = values.what
            }
            return found
        }
    }

    /// Where the name of a secret begins that ends right before the ":" or "=" at `sign`.
    private static func nameStart(before sign: Int, in text: NSString) -> Int? {
        var end = sign
        while end > 0, let scalar = Unicode.Scalar(text.character(at: end - 1)), scalar.properties.isWhitespace { end -= 1 }
        let start = max(0, end - valueNameLength)
        let match = valueName.firstMatch(in: text as String, range: NSRange(location: start, length: end - start))
        return match?.range.location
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
