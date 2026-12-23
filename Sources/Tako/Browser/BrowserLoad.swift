import Foundation

/// How opening a page ended, for the agent that asked. It tells the user "I've opened it" on the
/// strength of this, so an error page is an error here, not a success.
struct BrowserLoad: Equatable {
    var address: String
    var title: String
    /// False when the page was still loading at the time limit.
    var ended: Bool
    /// Chromium's name for a failed load, e.g. "ERR_CONNECTION_REFUSED".
    var error: String?
    var status: Int?

    /// A page asked for, to tell its own load from others that end meanwhile.
    struct Request {
        var page: String
        /// What the browser showed before.
        var shown: String?
        /// The number of the last load that had ended by then.
        var after: Int

        /// Whether the load that just ended is the page's. A new tab's about:blank, whatever
        /// is after it, and the page shown before can end first; a redirect ends at an address that wasn't asked for.
        func isAnswered(number: Int, url: String, aborted: Bool) -> Bool {
            guard number > after else { return false }
            if Self.same(url, page) { return true }
            return !aborted && !url.hasPrefix("about:blank") && !Self.same(url, shown ?? "")
        }

        private static func same(_ one: String, _ other: String) -> Bool {
            func plain(_ text: String) -> Substring { text.hasSuffix("/") ? text.dropLast() : text[...] }
            return plain(one) == plain(other)
        }
    }

    func report(in label: String) -> ControlResponse {
        if let error { return .failure("\(address) didn't load in @\(label): \(Self.explain(error))") }
        if let status, status >= 400 {
            return .failure("\(address) answered HTTP \(status); @\(label) shows that error page")
        }
        guard ended else { return .success(text: "@\(label) is still loading \(address). Check it with the browser tools before you say it's open") }
        let named = title.isEmpty || title == address ? address : "\"\(title)\" at \(address)"
        return .success(text: "showing \(named) in @\(label)")
    }

    private static func explain(_ error: String) -> String {
        switch error.replacingOccurrences(of: "net::", with: "") {
        case "ERR_CONNECTION_REFUSED": return "connection refused, so nothing is listening there. Is the server up? Check its port with list_terminals"
        case "ERR_NAME_NOT_RESOLVED": return "no such host. Check the address"
        case "ERR_FILE_NOT_FOUND": return "the file isn't there"
        case "ERR_ABORTED": return "the load was stopped: it may be a download, or another page took over"
        case let other: return other
        }
    }
}
