import Foundation

/// The pinned server. scripts/browser-mcp-tools.sh captures its handshake and tools into
/// BrowserMCPTools.swift; rerun it after changing this.
let chromeDevtoolsMCP = "chrome-devtools-mcp@1.10.1"
/// Of its files as npm has them (CloudBrowserProgram.digest). The same script writes it.
let chromeDevtoolsMCPHash = "b39f3465742e5f87386e25e1728ee984b6d4428f89538bf45a9ed2d2b0712aa8"

/// chrome-devtools-mcp's tools as Tako's agents are offered them. Every agent carries this list,
/// so it says each thing once, leaves out what the schema already shows, and folds the profiling
/// tools, which few turns need, into one.
enum BrowserToolList {
    /// How the pages of agents on cloud boxes are tagged; a page can't change its tag.
    static let cloudTagPrefix = "cloud:"

    static let instructions = "Each Tako agent has its own browser, shown to the user as a session. Tools act on yours unless you pass pageId, "
        + "so leave it out. new_page opens another tab and makes it the default; close_page closes only tabs you opened. "
        + "list_pages names every Tako browser by @label: pass another agent's pageId only when you mean to use its browser."

    struct Offered {
        var tools: [[String: Any]]
        /// Tools that take a pageId, which defaults to the agent's own browser.
        var pageScoped: Set<String>
    }

    static func offered(_ captured: [[String: Any]]) -> Offered {
        var tools: [[String: Any]] = [], scoped: Set<String> = []
        for tool in captured {
            guard let name = tool["name"] as? String else { continue }
            let schema = tool["inputSchema"] as? [String: Any] ?? [:]
            // close_page keeps pageId required: defaulting it would close the agent's own browser.
            if name != "close_page", (schema["properties"] as? [String: Any])?["pageId"] != nil { scoped.insert(name) }
            guard name != "resize_page", profilingTool(name) == nil else { continue }
            tools.append(shortened(tool, name: name, schema: schema))
        }
        tools.append(profiling)
        return Offered(tools: tools, pageScoped: scoped)
    }

    // MARK: - One tool

    private static func shortened(_ tool: [String: Any], name: String, schema: [String: Any]) -> [String: Any] {
        var properties = schema["properties"] as? [String: Any] ?? [:]
        // Tako opens tabs itself, always in the agent's own browser.
        if name == "new_page" { ["background", "isolatedContext", "timeout"].forEach { properties[$0] = nil } }
        for (key, value) in properties {
            guard var property = value as? [String: Any] else { continue }
            property["description"] = argumentText["\(name).\(key)"] ?? argumentText[key]
            for bound in ["minimum", "maximum"] where abs((property[bound] as? NSNumber)?.doubleValue ?? 0) > 1e15 { property[bound] = nil }
            if var items = property["items"] as? [String: Any], items["type"] as? String != "object" {
                items["description"] = nil
                property["items"] = items
            }
            properties[key] = property
        }
        var input: [String: Any] = ["type": "object", "properties": properties]
        let required = (schema["required"] as? [String] ?? []).filter { $0 != "pageId" || name == "close_page" }
        if !required.isEmpty { input["required"] = required }
        var short: [String: Any] = ["name": name, "inputSchema": input]
        short["description"] = toolText[name] ?? tool["description"]
        // A hint of false is what a client assumes anyway.
        if (tool["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true { short["annotations"] = ["readOnlyHint": true] }
        return short
    }

    private static let toolText = [
        "click": "Click an element.",
        "close_page": "Close a tab you opened with new_page. Your first browser and other agents' stay open.",
        "drag": "Drag one element onto another.",
        "emulate": "Set the page's viewport, color scheme, network, CPU, location, user agent or headers. This is how to change the page's size.",
        "evaluate_script": "Run a JavaScript function in the page and return its result as JSON.",
        "fill": "Type into an input or text area, or choose an option of a <select>.",
        "fill_form": "Fill several form elements at once. Prefer it to several fill or click calls.",
        "get_console_message": "One console message in full, by its id from list_console_messages.",
        "get_css_styles": "The CSS rules, inline and inherited styles that apply to an element, and which win.",
        "get_network_request": "One network request with its headers and bodies. Without reqid: the one selected in DevTools.",
        "handle_dialog": "Accept or dismiss an open browser dialog.",
        "hover": "Hover over an element.",
        "list_console_messages": "Console messages since the last navigation.",
        "list_network_requests": "Network requests since the last navigation.",
        "list_pages": "Every open Tako browser: page number, address and @label.",
        "navigate_page": "Go to a URL, or back, forward or reload.",
        "new_page": "Open a new tab in your own Tako browser and load a URL. It becomes your default page.",
        "press_key": "Press a key or combination, for what fill and type_text can't do (shortcuts, Enter, arrows).",
        "select_page": "Make a page the default for later calls.",
        "take_screenshot": "Screenshot of the page or one element.",
        "take_snapshot": "The page as text: its elements, each with the uid other tools take. Prefer it to a screenshot, and use the latest one.",
        "type_text": "Type into the focused input.",
        "upload_file": "Upload files through a file input, or an element that opens a file chooser.",
        "wait_for": "Wait until one of these texts appears on the page.",
    ]

    /// By argument, or `tool.argument` where one differs. An argument not listed here speaks for itself.
    private static let argumentText = [
        "pageId": "Default: your browser",
        "close_page.pageId": "From list_pages",
        "select_page.pageId": "From list_pages",
        "uid": "From take_snapshot",
        "take_screenshot.uid": "Element to capture, from take_snapshot. Default: the page",
        "includeSnapshot": "Also return a new snapshot",
        "filePath": "Save to this file instead of returning it",
        "requestFilePath": "Save the request body to this .network-request file",
        "responseFilePath": "Save the response body to this .network-response file",
        "timeout": "Milliseconds",
        "pageSize": "Default: all",
        "get_css_styles.pageSize": "Rules per page (default 10)",
        "pageIdx": "0-based",
        "types": "Only these types",
        "resourceTypes": "Only these types",
        "includePreservedMessages": "Also from the last 3 navigations",
        "includePreservedRequests": "Also from the last 3 navigations",
        "includeStackTraces": "Longer output",
        "serviceWorkerId": "Only from this service worker",
        "fill.value": "For checkboxes, toggles and radio buttons: \"true\" or \"false\"",
        "fill_form.elements": "value: \"true\" or \"false\" for checkboxes, toggles and radio buttons",
        "key": "E.g. \"Enter\", \"Control+A\", \"Control+Shift+R\". Modifiers: Control, Shift, Alt, Meta",
        "submitKey": "Pressed after typing, e.g. \"Enter\"",
        "function": "E.g. `() => document.title`, `async () => …`, or with args `(el) => el.innerText`",
        "args": "Element uids, passed to the function as elements",
        "dialogAction": "Answer to dialogs it opens: \"accept\" (default), \"dismiss\", or text for a prompt",
        "waitForStableDom": "Default true. Pass false when the script only reads",
        "networkConditions": "Omit to stop throttling",
        "cpuThrottlingRate": "Slowdown factor; 1 or omitted: none",
        "geolocation": "\"<latitude>,<longitude>\"; omit to clear",
        "userAgent": "\"\" clears it",
        "colorScheme": "\"auto\" resets it",
        "viewport": "\"<width>x<height>x<pixel ratio>[,mobile][,touch][,landscape]\", e.g. \"390x844x3,mobile,touch\"",
        "extraHttpHeaders": "JSON object sent with every request of this page until cleared with \"\"",
        "navigate_page.url": "Only for type url",
        "ignoreCache": "On reload",
        "handleBeforeUnload": "Answer to a beforeunload dialog (default accept)",
        "initScript": "JavaScript to run before the next page's own scripts",
        "quality": "0-100, for jpeg and webp",
        "fullPage": "The whole page, not only what's in view. Not with uid",
        "verbose": "The whole accessibility tree",
        "bringToFront": "Also show it on top",
        "upload_file.uid": "The file input, from take_snapshot",
    ]

    // MARK: - Profiling, five tools in one

    /// `performance`'s actions and the tools they stand for.
    private static let actions = [
        "start_trace": "performance_start_trace", "stop_trace": "performance_stop_trace", "insight": "performance_analyze_insight",
        "lighthouse": "lighthouse_audit", "heap_snapshot": "take_heapsnapshot",
    ]

    private static func profilingTool(_ name: String) -> String? { actions.first { $0.value == name }?.key }

    private static let profiling: [String: Any] = [
        "name": "performance",
        "description": "Profile the page. start_trace records loading and Core Web Vitals, by default reloading the page and stopping by itself "
            + "(navigate there first); stop_trace ends a trace started with autoStop false; insight explains one insight a trace listed "
            + "(its output calls this performance_analyze_insight); lighthouse audits accessibility, SEO and best practices; heap_snapshot saves memory use to filePath.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["start_trace", "stop_trace", "insight", "lighthouse", "heap_snapshot"]],
                "pageId": ["type": "number", "description": argumentText["pageId"] ?? ""],
                "reload": ["type": "boolean", "description": "start_trace"],
                "autoStop": ["type": "boolean", "description": "start_trace"],
                "filePath": ["type": "string", "description": "Traces: save the raw trace here (.json or .json.gz). heap_snapshot: a .heapsnapshot file, required"],
                "insightSetId": ["type": "string", "description": "insight: from the trace's list"],
                "insightName": ["type": "string", "description": "insight: e.g. \"LCPBreakdown\""],
                "mode": ["type": "string", "enum": ["navigation", "snapshot"], "description": "lighthouse: reload first (default), or audit the page as it is"],
                "device": ["type": "string", "enum": ["desktop", "mobile"], "description": "lighthouse"],
                "outputDirPath": ["type": "string", "description": "lighthouse: folder for its reports"],
            ],
            "required": ["action"],
        ],
    ]

    /// The call chrome-devtools-mcp understands: `performance` becomes the tool its action names.
    /// The original names still work, for agents that know them.
    static func unfolded(_ params: [String: Any]) -> Result<[String: Any], MCPToolError> {
        switch params["name"] as? String {
        case "resize_page":
            return .failure(MCPToolError(message: "a Tako browser has no window of its own to resize. Use emulate with viewport, e.g. \"1280x800x1\""))
        case "performance":
            var params = params, arguments = params["arguments"] as? [String: Any] ?? [:]
            guard let action = arguments.removeValue(forKey: "action") as? String, let tool = actions[action] else {
                return .failure(MCPToolError(message: "action must be start_trace, stop_trace, insight, lighthouse or heap_snapshot"))
            }
            params["name"] = tool
            params["arguments"] = arguments
            return .success(params)
        default:
            return .success(params)
        }
    }

    /// What to try when an input tool gave up on a page, added to its error.
    static func inputAdvice(tool: String, error: String) -> String? {
        guard ["click", "hover", "drag", "fill", "fill_form"].contains(tool) else { return nil }
        let text = error.lowercased()
        guard text.contains("did not become interactive") || text.contains("timed out") || text.contains("timeout") else { return nil }
        let retry = "The page may be busy or something may cover the element: take a new snapshot and try once more."
        guard tool == "click" else { return retry }
        return retry + " If it fails again, evaluate_script with function `(el) => el.click()` and the uid in args does it from a script; "
            + "say so when you report, since a scripted click skips what a real one checks."
    }
}

/// Which page number means which Tako browser. chrome-devtools-mcp numbers its pages afresh each
/// time it starts, which Tako causes itself (a new tab), so a number the agent was told earlier can
/// come to mean another agent's page. The number keeps the meaning it had when it was told.
struct BrowserPages {
    /// The running server's numbers.
    var current: [Int: String] = [:]
    /// The numbers the agent last saw.
    private(set) var told: [Int: String] = [:]

    /// The agent was shown the current numbers.
    mutating func tell() { told = current }

    func number(of label: String) -> Int? { current.filter { $0.value == label }.keys.min() }

    /// The page an agent's `pageId` names: a number it was told, or a browser's @label.
    func resolve(_ given: Any) -> Result<Int, MCPToolError> {
        let text = "\(given)".trimmingCharacters(in: .whitespaces)
        let label: String
        if let number = Int(text) ?? (given as? NSNumber)?.intValue {
            guard let known = told[number] ?? current[number] else { return .failure(unknown("page \(number)")) }
            label = known
        } else {
            label = text.hasPrefix("@") ? String(text.dropFirst()) : text
        }
        return number(of: label).map { .success($0) } ?? .failure(unknown("@\(label)"))
    }

    private func unknown(_ page: String) -> MCPToolError {
        MCPToolError(message: "\(page) isn't an open Tako browser, or is still loading. Open now: \(listing). Leave out pageId to use your own")
    }

    var listing: String {
        current.isEmpty ? "none" : current.sorted { $0.key < $1.key }.map { "\($0.key) @\($0.value)" }.joined(separator: ", ")
    }
}
