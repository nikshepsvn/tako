import Foundation

/// Conservative detection of tokens and keys in text that is about to leave the user's hands:
/// Sumi's notes file (readable by the whole Mac) and Tako Link messages to a friend. It only
/// needs to catch the shapes credentials actually take; a false alarm costs a rewrite, a miss
/// costs a leaked key.
///
/// The patterns take time that grows with the text and no faster, however it looks: two places a
/// match could start never read the same run of characters. They ask for the shortest run that
/// counts, as only whether there is one matters: on a run of a million the matcher gives up.
enum SecretScan {
    private static let patterns: [(what: String, pattern: NSRegularExpression)] = [
        ("an API key", #"\b(sk|pk|rk)[-_][A-Za-z0-9_-]{16}"#),
        ("a GitHub token", #"\b(gh[pousr]_[A-Za-z0-9]{20}|github_pat_[A-Za-z0-9_]{20})"#),
        ("an AWS access key", #"\bAKIA[0-9A-Z]{16}\b"#),
        ("a Slack token", #"\bxox[abposr]-[A-Za-z0-9-]{10}"#),
        ("a Google API key", #"\bAIza[0-9A-Za-z_-]{35}"#),
        ("a private key", #"-----BEGIN [A-Z ]*PRIVATE KEY"#),
        // Its middle part is what tells it apart, so only the end of the first is looked at.
        ("a JSON web token", #"[A-Za-z0-9_-]{8}\.eyJ[A-Za-z0-9_-]{8}[A-Za-z0-9_-]*\.[A-Za-z0-9_-]{8}"#),
        ("a bearer token", #"\bbearer\s+[A-Za-z0-9._~+/=-]{20}"#),
        ("a password in a URL", #"://[^\s/:@]+:[^\s/@]{3}[^\s/@]*@"#),
        ("a password or token", #"\b(password|passwd|secret|api[_-]?key|token)\s*[:=]\s*\S{6}"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1, options: .caseInsensitive)) }

    /// What kind of secret `text` seems to contain, or nil.
    static func reason(_ text: String) -> String? {
        let whole = NSRange(text.startIndex..., in: text)
        return patterns.first { $0.pattern.firstMatch(in: text, range: whole) != nil }?.what
    }
}
