import Foundation

/// What a cloud agent's browser tools need of Tako: its tabs. The app's is CloudBrowserTabs; tests
/// bring their own.
protocol CloudBrowserHost: Sendable {
    /// The agent's open tabs, first one first; opens the first when there is none.
    func tabs() async -> Result<[CloudBrowserTab], MCPToolError>
    func open(_ url: String) async -> Result<CloudBrowserTab, MCPToolError>
    func close(_ tab: CloudBrowserTab) async
    /// Shows "@agent · click" on the tab.
    func note(tool: String, on tab: CloudBrowserTab) async
    /// What the proxy refused since then, in words.
    func refused(since: Date) async -> [String]
    /// The helper, started on these tabs.
    func startHelper(_ tabs: [CloudBrowserTab]) async -> Result<any CloudBrowserTooling, MCPToolError>
}

struct CloudBrowserTab: Hashable, Sendable {
    /// Its session in Tako.
    var id: UUID
    var target: DevToolsGate.Tab
    var title = ""
    var url = ""

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.target == b.target }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// chrome-devtools-mcp behind the gate.
protocol CloudBrowserTooling: AnyObject, Sendable {
    var isRunning: Bool { get }
    func call(_ tool: String, _ arguments: [String: Any], seconds: Double) async throws -> [String: Any]
    func add(_ tab: DevToolsGate.Tab)
    func remove(_ tab: DevToolsGate.Tab)
    func watch(for text: String)
    var marked: DevToolsGate.Tab? { get }
    func takeDialogs() -> [String]
    func stop()
}

/// One cloud agent's browser tools: its calls one after another, on its own tabs alone. The page
/// numbers it is told are Tako's (1 is its first tab) and stay the same while a tab is open.
actor CloudBrowserAgent {
    private let host: any CloudBrowserHost
    private var helper: (any CloudBrowserTooling)?
    /// The tabs the helper was given, and its number for each.
    private var given: Set<DevToolsGate.Tab> = []
    private var helperPages: [DevToolsGate.Tab: Int] = [:]
    private var numbers: [UUID: Int] = [:]
    private var lastNumber = 0
    private var current: UUID?
    private var running: Task<Void, Never>?
    private(set) var lastUsed = Date()
    private var waitingCalls = 0
    /// Calls an agent may have waiting; it sends them one or a few at a time.
    static let maxWaiting = 8

    init(host: any CloudBrowserHost) { self.host = host }

    var isBusy: Bool { waitingCalls > 0 }
    var hasHelper: Bool { helper?.isRunning == true }

    func stopHelper() {
        helper?.stop()
        helper = nil
        given = []
        helperPages = [:]
    }

    /// The result of `tools/call`.
    func call(_ params: [String: Any]) async -> [String: Any] {
        guard waitingCalls < Self.maxWaiting else { return Self.error("too many browser calls at once. Wait for the ones you made") }
        let checked: CloudBrowserTools.Call
        switch CloudBrowserTools.checked(params) {
        case .success(let call): checked = call
        case .failure(let error): return Self.error(error.message)
        }
        waitingCalls += 1
        defer { waitingCalls -= 1 }
        // An actor lets the next call in while this one waits, so they queue up by hand.
        let before = running
        nonisolated(unsafe) var result: [String: Any] = [:]
        let call = checked
        let task = Task {
            await before?.value
            result = await run(call)
        }
        running = task
        await task.value
        lastUsed = Date()
        return result
    }

    private func run(_ call: CloudBrowserTools.Call) async -> [String: Any] {
        lastUsed = Date()
        let started = Date()
        var tabs: [CloudBrowserTab]
        switch await host.tabs() {
        case .success(let open): tabs = open
        case .failure(let error): return Self.error(error.message)
        }
        number(tabs)
        guard let first = tabs.first else { return Self.error("the browser isn't open") }
        if call.tool == "list_pages" { return Self.text(listing(tabs)) }
        if call.tool == "new_page" { return await open(call.arguments["url"] as? String ?? "about:blank", started: started) }
        var tab = tabs.first { $0.id == current } ?? first
        if let given = call.pageId {
            guard let named = tabs.first(where: { numbers[$0.id].map(String.init) == "\(given)".trimmingCharacters(in: .whitespaces) }) else {
                return Self.error("you have no page \("\(given)".prefix(40)). Yours:\n" + listing(tabs))
            }
            tab = named
        } else if call.tool == "close_page" || call.tool == "select_page" {
            return Self.error("pageId is missing. Your pages:\n" + listing(tabs))
        }
        switch call.tool {
        case "select_page":
            current = tab.id
            return Self.text(listing(tabs))
        case "close_page":
            guard tab.id != first.id else { return Self.error("your first page stays open; close_page is for tabs you opened with new_page") }
            await host.close(tab)
            helper?.remove(tab.target)
            tabs.removeAll { $0.id == tab.id }
            if current == tab.id { current = nil }
            return Self.text("Closed.\n" + listing(tabs))
        default: break
        }
        await host.note(tool: call.tool, on: tab)
        return await use(call, on: tab, tabs: tabs, started: started)
    }

    private func open(_ url: String, started: Date) async -> [String: Any] {
        switch await host.open(url) {
        case .failure(let error): return Self.error(error.message)
        case .success(let tab):
            number([tab])
            current = tab.id
            let notes = await host.refused(since: started)
            return Self.text((["Opened page \(numbers[tab.id] ?? 0), now your current one: \(tab.url)"] + notes).joined(separator: "\n"))
        }
    }

    private func number(_ tabs: [CloudBrowserTab]) {
        for tab in tabs where numbers[tab.id] == nil {
            lastNumber += 1
            numbers[tab.id] = lastNumber
        }
    }

    private func listing(_ tabs: [CloudBrowserTab]) -> String {
        let chosen = tabs.first { $0.id == current }?.id ?? tabs.first?.id
        return tabs.map { tab in
            let title = tab.title.isEmpty || tab.title == tab.url ? "" : tab.title.prefix(200) + " "
            return "\(numbers[tab.id] ?? 0): \(title)\(tab.url.prefix(2000))" + (tab.id == chosen ? " [current]" : "")
        }.joined(separator: "\n")
    }

    // MARK: - The helper

    private func use(_ call: CloudBrowserTools.Call, on tab: CloudBrowserTab, tabs: [CloudBrowserTab], started: Date) async -> [String: Any] {
        do {
            let page: Int
            switch try await helperPage(of: tab, tabs: tabs) {
            case .success(let number): page = number
            case .failure(let error): return Self.error(error.message)
            }
            guard let helper else { return Self.error("the browser tools stopped. Call the tool again") }
            _ = helper.takeDialogs()
            var arguments = call.arguments
            arguments["pageId"] = page
            nonisolated(unsafe) let sent = arguments
            nonisolated(unsafe) let raw = try await helper.call(call.tool, sent, seconds: CloudBrowserTools.callSeconds)
            var result = CloudBrowserTools.fitted(Self.told(raw, tool: call.tool), shrink: { CloudBrowserImage.fitted($0) })
            var notes = await host.refused(since: started)
            let dialogs = helper.takeDialogs()
            if !dialogs.isEmpty { notes.append("The page opened \(dialogs.joined(separator: ", then ")); Tako answered (OK, or Cancel for a prompt).") }
            if result["isError"] as? Bool == true, let advice = BrowserToolList.inputAdvice(tool: call.tool, error: Self.words(result)) { notes.append(advice) }
            if !notes.isEmpty { result["content"] = (result["content"] as? [[String: Any]] ?? []) + [["type": "text", "text": notes.joined(separator: "\n")]] }
            return result
        } catch CloudBrowserHelper.Failure.tooLong {
            return Self.error("the answer was too large to take. Ask for less: one element, a smaller page, or a script that returns only what you need")
        } catch CloudBrowserHelper.Failure.timedOut {
            // It may be stuck on that call, and every later one would wait behind it.
            stopHelper()
            return Self.error("the page didn't answer in \(Int(CloudBrowserTools.callSeconds)) seconds. Navigate again or try something smaller")
        } catch {
            stopHelper()
            return Self.error("the browser tools stopped before answering. Call the tool again; if it asked for something very large, ask for less")
        }
    }

    /// The helper's own list of pages follows some answers; the numbers in it aren't the agent's.
    private static func told(_ result: [String: Any], tool: String) -> [String: Any] {
        var result = result
        result["content"] = (result["content"] as? [[String: Any]] ?? []).map { item in
            guard let text = item["text"] as? String, let pages = text.range(of: "\n## Pages\n") else { return item }
            var lines = text[pages.upperBound...].components(separatedBy: "\n")
            while let line = lines.first, line.first?.isNumber == true { lines.removeFirst() }
            var item = item
            item["text"] = ([String(text[..<pages.lowerBound])] + lines).joined(separator: "\n")
            return item
        }
        return result
    }

    /// The helper's number for the tab, starting the helper, or telling it of new tabs, first.
    private func helperPage(of tab: CloudBrowserTab, tabs: [CloudBrowserTab]) async throws -> Result<Int, MCPToolError> {
        if helper?.isRunning != true {
            stopHelper()
            switch await host.startHelper(tabs) {
            case .success(let started): helper = started
            case .failure(let error): return .failure(error)
            }
            given = Set(tabs.map(\.target))
        }
        guard let helper else { return .failure(MCPToolError(message: "the browser tools didn't start")) }
        for other in tabs where given.insert(other.target).inserted { helper.add(other.target) }
        if let known = helperPages[tab.target] { return .success(known) }
        // A new tab takes the helper a moment to notice.
        for attempt in 0..<20 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            let answer = try await helper.call("list_pages", [:], seconds: 20)
            let open = Self.pageNumbers(Self.words(answer)).filter { !helperPages.values.contains($0) }
            if open.count == 1, given.count == 1 {
                helperPages[tab.target] = open[0]
                return .success(open[0])
            }
            for number in open { try await learn(number, helper) }
            if let known = helperPages[tab.target] { return .success(known) }
        }
        return .failure(MCPToolError(message: "the page isn't ready yet. Call the tool again"))
    }

    /// Which tab a helper's number means: its page is asked something harmless, and the gate sees
    /// where that goes. What pages say of themselves proves nothing.
    private func learn(_ number: Int, _ helper: any CloudBrowserTooling) async throws {
        let word = UUID().uuidString
        helper.watch(for: word)
        _ = try await helper.call("evaluate_script", ["pageId": number, "function": "() => '\(word)'", "waitForStableDom": false], seconds: 20)
        if let tab = helper.marked { helperPages[tab] = number }
    }

    /// "2: Title (address) [selected]", one line each.
    static func pageNumbers(_ text: String) -> [Int] {
        text.components(separatedBy: "\n").compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return Int(line[..<colon])
        }
    }

    static func words(_ result: [String: Any]) -> String {
        (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func text(_ text: String) -> [String: Any] { ["content": [["type": "text", "text": text]]] }
    static func error(_ text: String) -> [String: Any] { ["content": [["type": "text", "text": text]], "isError": true] }
}

extension CloudBrowserHelper: CloudBrowserTooling {
    func add(_ tab: DevToolsGate.Tab) { gate.add(tab) }
    func remove(_ tab: DevToolsGate.Tab) { gate.remove(tab) }
    func watch(for text: String) { gate.watch(for: text) }
    var marked: DevToolsGate.Tab? { gate.marked }
    func takeDialogs() -> [String] { gate.takeDialogs() }
}
