import Foundation

/// The browser tools as an agent on a box gets them: the list local agents have (BrowserToolList),
/// less what names a file on this Mac or speaks for the whole browser. A call is held to that
/// list, arguments included, before anything on this Mac acts on it.
enum CloudBrowserTools {
    static let instructions = "You have a browser of your own, which the user sees in Tako on their Mac. It has no sign-ins of the user, only what "
        + "the agents on your box signed in to. In it localhost is your box: open a dev server you started here by its own port, a few seconds "
        + "after it started. The user's Mac and their network can't be opened. Tools act on your current tab; leave out pageId unless you mean another "
        + "of your tabs. Alerts and confirms are accepted by themselves. Files can't be uploaded or saved: screenshots and text come back to you."

    /// Not offered: they read or write files, or see more than the agent's pages (profiling), or
    /// answer dialogs Tako answers.
    static let left: Set<String> = ["upload_file", "performance", "handle_dialog"]
    static let leftArguments: Set<String> = ["filePath", "requestFilePath", "responseFilePath", "outputDirPath", "bringToFront", "dialogAction",
                                             "handleBeforeUnload", "serviceWorkerId"]
    /// Tako does these itself.
    static let own: Set<String> = ["list_pages", "new_page", "close_page", "select_page"]

    private static let text = [
        "list_pages": "Your open tabs.",
        "close_page": "Close a tab you opened with new_page. Your first one stays open.",
        "new_page": "Open a new tab and load a URL. It becomes your current tab.",
        "select_page": "Make one of your tabs the current one.",
    ]

    static func offered(_ captured: [[String: Any]]) -> [[String: Any]] {
        BrowserToolList.offered(captured).tools.compactMap { tool in
            guard let name = tool["name"] as? String, !left.contains(name) else { return nil }
            var tool = tool
            tool["description"] = text[name] ?? tool["description"]
            guard var schema = tool["inputSchema"] as? [String: Any], var properties = schema["properties"] as? [String: Any] else { return tool }
            leftArguments.forEach { properties[$0] = nil }
            if properties["pageId"] != nil { properties["pageId"] = ["type": "number", "description": name.hasSuffix("_page") && own.contains(name) ? "From list_pages" : "Default: your current tab"] }
            schema["properties"] = properties
            tool["inputSchema"] = schema
            return tool
        }
    }

    /// chrome-devtools-mcp's handshake and tools, captured (BrowserMCPTools.swift): answering
    /// these starts nothing.
    static let captured: [String: Any] = (try? JSONSerialization.jsonObject(with: Data(browserMCPCapture.utf8))) as? [String: Any] ?? [:]
    nonisolated(unsafe) static let list = offered(captured["tools"] as? [[String: Any]] ?? [])
    private static let argumentNames: [String: Set<String>] = Dictionary(uniqueKeysWithValues: list.compactMap { tool in
        guard let name = tool["name"] as? String else { return nil }
        return (name, Set(((tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]).keys))
    })

    // MARK: - A call

    struct Call {
        var tool: String
        var arguments: [String: Any]
        var pageId: Any?
    }

    /// How long one call may take, and the longest wait an agent may ask for.
    static let callSeconds = 90.0, longestWait = 60_000

    static func checked(_ params: [String: Any]) -> Result<Call, MCPToolError> {
        func refuse(_ text: String) -> Result<Call, MCPToolError> { .failure(MCPToolError(message: text)) }
        let tool = params["name"] as? String ?? ""
        guard let allowed = argumentNames[tool] else {
            if tool == "upload_file" { return refuse("files on your box can't be uploaded from here. For a small one, use evaluate_script: put a File in a DataTransfer and set it as the input's files") }
            return refuse(left.contains(tool) || tool == "resize_page" ? "\(tool) isn't available to agents on a cloud box" : "unknown tool: \(tool.prefix(60))")
        }
        var arguments = params["arguments"] as? [String: Any] ?? [:]
        for name in arguments.keys.sorted() where !allowed.contains(name) {
            if leftArguments.contains(name) { return refuse("\(name) isn't available on a cloud box: it names something on the user's Mac. Leave it out and the result comes back to you") }
            return refuse("\(tool) has no argument \(name.prefix(60))")
        }
        let page = arguments.removeValue(forKey: "pageId")
        if let url = arguments["url"], !isPage(url as? String) {
            return refuse("only http and https pages can be opened (in this browser, localhost is your box)")
        }
        if let wait = arguments["timeout"] as? NSNumber { arguments["timeout"] = min(max(0, wait.intValue), longestWait) }
        if tool == "press_key", let key = arguments["key"] as? String, usesClipboard(combination: key) {
            return refuse(clipboardIsTheUsers + ". Read text with evaluate_script or take_snapshot, and write it with fill or type_text")
        }
        if tool == "take_screenshot", arguments["format"] == nil {
            arguments["format"] = "jpeg"
            arguments["quality"] = arguments["quality"] ?? 80
        }
        return .success(Call(tool: tool, arguments: arguments, pageId: page is NSNull ? nil : page))
    }

    /// A web page, or an empty one. Never a file, Chromium's own pages, or a script.
    static func isPage(_ address: String?) -> Bool {
        guard let address = address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return address == "about:blank" || address.hasPrefix("http://") || address.hasPrefix("https://")
    }

    static let clipboardIsTheUsers = "copy, cut and paste would use the clipboard of the user's Mac"

    static func usesClipboard(combination: String) -> Bool {
        let parts = combination.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        func holds(_ names: String...) -> Bool { parts.dropLast().contains { part in names.contains { part.hasPrefix($0) } } }
        return usesClipboard(key: parts.last ?? "", modifiers: (holds("control") ? 2 : 0) | (holds("meta") ? 4 : 0) | (holds("shift") ? 8 : 0))
    }

    /// Whether Chromium may copy, cut or paste at this key, past what the page is kept from
    /// (CloudPageGuard). It goes by a key's number (Windows' own) or by its name, whichever says so:
    /// on a Mac Insert with Control or Shift, Delete with Shift, and the keys Copy, Cut and Paste.
    /// `modifiers` as DevTools counts them: 1 Alt, 2 Control, 4 Meta, 8 Shift.
    static func usesClipboard(key: String, number: Int = 0, modifiers: Int) -> Bool {
        let key = key.lowercased()
        if ["copy", "cut", "paste"].contains(key) { return true }
        // The keypad's 0 and full stop are Insert and Delete.
        if number == 45 || ["insert", "numpad0"].contains(key) { return modifiers & 14 != 0 }
        if number == 46 || ["delete", "numpaddecimal"].contains(key) { return modifiers & 8 != 0 }
        return (number == 86 || ["v", "keyv"].contains(key)) && modifiers & 6 != 0
    }

    // MARK: - An answer

    /// What one answer may bring back over the tunnel.
    static let maxText = 100_000, maxImage = 500_000
    static let tooLarge = "The screenshot is too large to send. Take one of an element (uid), or without fullPage."

    /// `shrink` makes an image fit `maxImage` bytes, or gives up.
    static func fitted(_ result: [String: Any], shrink: (Data) -> (data: Data, type: String)?) -> [String: Any] {
        var left = maxText
        var fitted: [[String: Any]] = []
        for item in result["content"] as? [[String: Any]] ?? [] {
            switch item["type"] as? String {
            case "text":
                let text = item["text"] as? String ?? ""
                guard left > 0 else { continue }
                fitted.append(["type": "text", "text": cut(text, to: left)])
                left -= text.utf8.count
            case "image":
                guard let raw = (item["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { continue }
                if let small = shrink(raw), small.data.count <= maxImage {
                    fitted.append(["type": "image", "data": small.data.base64EncodedString(), "mimeType": small.type])
                } else {
                    fitted.append(["type": "text", "text": tooLarge])
                }
            // Links and embedded files would name something on this Mac.
            default: continue
            }
        }
        var reply: [String: Any] = ["content": fitted]
        if result["isError"] as? Bool == true { reply["isError"] = true }
        return reply
    }

    private static func cut(_ text: String, to limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        let kept = String(decoding: text.utf8.prefix(limit), as: UTF8.self)
        return kept + "\n[Cut here: \(text.utf8.count / 1000) KB is more than one answer may hold. Ask for less, such as fewer items per page, or read the part you need with evaluate_script.]"
    }
}
