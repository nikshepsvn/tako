import SwiftUI
import CefSwiftUI

/// A browser session's content: a Safari-style bar over its Chromium page, and a start page
/// while nothing is loaded.
struct BrowserPane: View {
    let browser: AgentBrowser
    let model: CefWebViewModel
    let label: String
    @ObservedObject var store: SessionStore
    /// False until the tile is first shown (or an agent asks): no Chromium page exists yet.
    var isLive = true
    /// Set for a cloud agent's browser.
    var cloudPage: CloudBrowserPage?

    static let barHeight: CGFloat = 42

    private var isBlank: Bool { model.url == nil || model.url?.absoluteString == "about:blank" || CloudBrowserPage.isOwn(model.url) }

    var body: some View {
        VStack(spacing: 0) {
            BrowserBar(browser: browser, model: model, label: label, cloudPage: cloudPage,
                       cloudMark: cloudPage.map { CloudMark.text(owner: $0.owner, in: store) })
            ZStack {
                if let tile = cloudPage?.tile {
                    CloudTileView(tile: tile).id(ObjectIdentifier(tile))
                } else if cloudPage == nil && isLive && browser.isRunning {
                    CefWebView(model: model)
                }
                if let cloudPage, let problem = cloudPage.problem {
                    AppKitLayer {
                        BrowserStoppedPage(text: BrowserStop(title: "Browser unavailable", detail: problem)) { cloudPage.reload() }
                    }
                    .id(problem)
                } else if isLive && (isBlank || (cloudPage == nil && !browser.isRunning)) {
                    // Hosted as its own AppKit view: Chromium's view would otherwise draw over it.
                    AppKitLayer {
                        BrowserStartPage(label: label, error: cloudPage != nil || browser.isRunning ? nil : browser.startError,
                                         servers: servers, isCloud: cloudPage != nil,
                                         open: { url in cloudPage.map { $0.load(url) } ?? model.load(url) })
                    }
                } else if isLive, model.terminated != nil {
                    AppKitLayer {
                        BrowserStoppedPage(text: cloudPage?.stop ?? .text(byGuard: FloodGuard.shared.stoppedJustNow)) { model.reload() }
                    }
                }
            }
        }
        .background(Color(nsColor: Theme.terminalBackground))
    }

    /// Dev servers running in Tako, offered as one-click destinations.
    private var servers: [(label: String, port: Int)] {
        guard let cloudPage else { return store.sessions.flatMap { session in session.ports.map { (label: session.label, port: $0) } } }
        // Only its own box's, by the box's numbers: that is all it can open. Opening one opens the port.
        guard let box = CloudBrowsers.shared.box(of: cloudPage.owner) else { return [] }
        return store.sessions.filter { CloudBrowsers.shared.box(of: $0.id) == box }.flatMap { session in
            Set(session.ports.compactMap { ForwardedPorts.entry($0)?.remote } + session.boxPorts.map(\.remote)).sorted().map { (label: session.label, port: $0) }
        }
    }
}

// MARK: - Bar

private struct BrowserBar: View {
    let browser: AgentBrowser
    let model: CefWebViewModel
    let label: String
    var cloudPage: CloudBrowserPage?
    var cloudMark: String?
    @State private var address = ""
    @State private var editing = false
    @FocusState private var fieldFocused: Bool

    /// Only actions on this browser: several agents may be driving browsers at once.
    private var activity: AgentBrowser.Activity? { browser.activity.flatMap { $0.browser == label ? $0 : nil } }
    private var currentURL: URL? { model.url?.absoluteString == "about:blank" || CloudBrowserPage.isOwn(model.url) ? nil : model.url }

    var body: some View {
        HStack(spacing: 2) {
            BarButton(symbol: "chevron.left", help: "Back") { model.goBack() }
                .disabled(!model.canGoBack)
            BarButton(symbol: "chevron.right", help: "Forward") { model.goForward() }
                .disabled(!model.canGoForward)
            BarButton(symbol: model.isLoading ? "xmark" : "arrow.clockwise", help: model.isLoading ? "Stop" : "Reload") {
                model.isLoading ? model.stopLoading() : cloudPage.map { $0.reload() } ?? model.reload()
            }
            .disabled(currentURL == nil)
            if let cloudMark { CloudMark(text: cloudMark).padding(.leading, Space.xs) }
            addressField
                .padding(.horizontal, 6)
            if let activity {
                AgentActivityPill(activity: activity)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            menu
        }
        .padding(.horizontal, 8)
        .frame(height: BrowserPane.barHeight)
        .animation(.easeOut(duration: 0.2), value: activity)
        .overlay(alignment: .bottom) { LoadProgress(progress: model.isLoading ? model.estimatedProgress : nil) }
        .onChange(of: model.url) { _, _ in if !editing { address = currentURL?.absoluteString ?? "" } }
    }

    // MARK: Address

    private var addressField: some View {
        ZStack {
            TextField("", text: $address, prompt: Text("Search or enter address"))
                .textFieldStyle(.plain)
                .font(Typeface.callout)
                .focused($fieldFocused)
                .onSubmit(navigate)
                .onExitCommand { fieldFocused = false }
                .opacity(editing ? 1 : 0)
                .padding(.horizontal, 10)
            if !editing {
                AddressSummary(url: currentURL)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: beginEditing)
            }
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
            .fill(Color.primary.opacity(editing ? 0.09 : 0.055)))
        .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
            .strokeBorder(editing ? Color.accentColor.opacity(0.7) : Color.clear, lineWidth: 1))
        .onChange(of: fieldFocused) { _, focused in if !focused { editing = false } }
    }

    private func beginEditing() {
        address = currentURL?.absoluteString ?? ""
        editing = true
        fieldFocused = true
    }

    private func navigate() {
        defer { fieldFocused = false }
        guard let target = resolveAddress(address) else { return }
        cloudPage.map { $0.load(target) } ?? model.load(target)
    }

    // MARK: Menu

    private var menu: some View {
        Menu {
            Button("Open in Google Chrome") { openInChrome() }.disabled(currentURL == nil || opensOnlyHere)
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(currentURL?.absoluteString ?? "", forType: .string)
            }
            .disabled(currentURL == nil)
            Divider()
            if let box = cloudPage?.box {
                // What its pages asked for and Tako refused; the user may open it to them.
                ForEach(CloudBrowsers.shared.refused(in: box), id: \.address) { refusal in
                    Button("Allow \(refusal.address)…") { CloudBrowsers.shared.allow(refusal, box: box) }
                }
            }
            if cloudPage == nil {
                Button("Import Chrome Logins…") { BrowserLogins.importFromChrome(reload: model) }
            }
            // Not yet for a page in another process.
            if cloudPage == nil {
                Button("Developer Tools") { model.browser?.toggleDevTools() }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(Typeface.headline)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("More browser actions")
    }

    /// In a cloud agent's browser localhost is its box; in Chrome it is this Mac.
    private var opensOnlyHere: Bool {
        guard cloudPage != nil, let host = currentURL?.host() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || IPAddress(host)?.isLoopback == true
    }

    private func openInChrome() {
        guard let url = currentURL,
              let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            if let url = currentURL { NSWorkspace.shared.open(url) }
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// "Cloud · @api": whose browser this is, drawn by Tako where no page reaches. On every tile,
/// address bar and sidebar row of a cloud agent's browser, whatever its page shows.
struct CloudMark: View {
    let text: String

    @MainActor static func text(owner: UUID?, in store: SessionStore?) -> String {
        guard let name = store?.sessions.first(where: { $0.id == owner })?.label else { return "Cloud" }
        // The mark is never cut, so a long name is.
        return "Cloud · @" + (name.count > 20 ? name.prefix(19) + "…" : name)
    }

    var body: some View {
        Tag(text: text, tint: Tone.text)
            .layoutPriority(2)
            .help("A cloud agent's browser, not one of yours. What you type or sign in to here, every agent on its box can use.")
            .accessibilityLabel(text + ", a cloud agent's browser")
    }
}

/// At rest the field reads like Safari's: a security glyph, the host, and a dimmed path.
private struct AddressSummary: View {
    let url: URL?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(Typeface.micro.weight(.semibold))
                .foregroundStyle(.secondary)
            if let url, let host = url.host() {
                (Text(host + (url.port.map { ":\($0)" } ?? "")).foregroundStyle(.primary)
                    + Text(path(of: url)).foregroundStyle(.tertiary))
                    .font(Typeface.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("Search or enter address")
                    .font(Typeface.callout)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
    }

    private var symbol: String {
        guard let url else { return "magnifyingglass" }
        if url.scheme == "https" { return "lock.fill" }
        if url.host() == "localhost" || url.host() == "127.0.0.1" || url.host()?.hasSuffix(".localhost") == true { return "server.rack" }
        return "globe"
    }

    private func path(of url: URL) -> String {
        let path = url.path()
        return path == "/" || path.isEmpty ? "" : path
    }
}

private struct BarButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Typeface.callout.weight(.semibold))
                .foregroundStyle(isEnabled ? Color.secondary : Color.secondary.opacity(0.35))
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(Color.primary.opacity(hovering && isEnabled ? 0.08 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// "@api · click": who is driving the page right now.
private struct AgentActivityPill: View {
    let activity: AgentBrowser.Activity
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(Palette.working)
                .frame(width: 6, height: 6)
                .opacity(pulse ? 0.35 : 1)
            Text("@\(activity.agent)").fontWeight(.semibold)
            Text(activity.action).foregroundStyle(.secondary)
        }
        .font(Typeface.caption)
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Palette.working.opacity(0.14)))
        .overlay(Capsule().strokeBorder(Palette.working.opacity(0.3), lineWidth: 0.5))
        .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true } }
        .help("@\(activity.agent) is using the browser")
    }
}

/// A hairline under the bar that fills while a page loads.
private struct LoadProgress: View {
    let progress: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.07))
                if let progress {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * max(0.08, min(progress, 1)))
                        .animation(.easeOut(duration: 0.25), value: progress)
                }
            }
        }
        .frame(height: progress == nil ? 0.5 : 2)
    }
}

// MARK: - Start page

private struct BrowserStartPage: View {
    let label: String
    let error: String?
    let servers: [(label: String, port: Int)]
    var isCloud = false
    let open: (URL) -> Void

    private static let cloudText = "A cloud agent drives this browser on your Mac. It has none of your logins, and can't open this Mac or its network, "
        + "only the internet and its own box. What you sign in to here, every agent on that box can use. Tako forgets it when it quits, when the box stops, "
        + "and once no agent there has a browser: they ended, sleep or moved, or you closed their browsers."

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(Palette.working.opacity(0.14)).frame(width: 58, height: 58)
                Image(systemName: error == nil ? "globe" : "exclamationmark.triangle")
                    .font(Typeface.title.weight(.light))
                    .foregroundStyle(error == nil ? Palette.working : Palette.attention)
            }
            VStack(spacing: 6) {
                Text(error == nil ? "@\(label)" : "Browser unavailable")
                    .font(error == nil ? Typeface.code.weight(.semibold) : Typeface.title)
                Text(error ?? (isCloud ? Self.cloudText : "Agents drive this browser as @\(label) and you can step in anytime. Every Tako browser shares one set of logins."))
                    .font(Typeface.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            if error == nil && !servers.isEmpty {
                VStack(spacing: 8) {
                    Text(isCloud ? "Running on the box" : servers.contains { DevServer(port: $0.port).box != nil } ? "Dev servers" : "Running locally")
                        .font(Typeface.caption.weight(.semibold))
                        .foregroundStyle(Tone.muted)
                    FlowLayout(spacing: 6) {
                        ForEach(servers, id: \.port) { server in
                            let address = DevServer(port: server.port)
                            // In a cloud agent's browser localhost is the box.
                            let url = isCloud ? URL(string: "http://localhost:\(server.port)") : address.url
                            Button { if let url { open(url) } } label: {
                                HStack(spacing: 5) {
                                    Text(isCloud ? ":\(server.port)" : address.label).font(Typeface.codeSmall.weight(.semibold))
                                        .foregroundStyle(Palette.running)
                                    Text(server.label).font(Typeface.caption).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                            .help(isCloud ? "Open http://localhost:\(server.port) on the box" : address.help)
                        }
                    }
                    .frame(maxWidth: 340)
                }
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Theme.terminalBackground))
    }
}

/// What a tile shows once its page's process is gone; Chromium itself leaves it blank.
private struct BrowserStoppedPage: View {
    /// As it was when the page stopped; the guard forgets.
    @State var text: BrowserStop
    let reload: () -> Void

    init(text: BrowserStop, reload: @escaping () -> Void) {
        _text = State(initialValue: text)
        self.reload = reload
    }

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(Palette.attention.opacity(0.14)).frame(width: 58, height: 58)
                Image(systemName: "exclamationmark.triangle")
                    .font(Typeface.title.weight(.light))
                    .foregroundStyle(Palette.attention)
            }
            VStack(spacing: 6) {
                Text(text.title).font(Typeface.title)
                Text(text.detail)
                    .font(Typeface.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            Button("Reload", action: reload).buttonStyle(.primaryAction)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: Theme.terminalBackground))
    }
}

/// Hosts SwiftUI content in its own NSView so it stacks above sibling AppKit views (Chromium's)
/// in a ZStack; plain SwiftUI content draws beneath them.
private struct AppKitLayer<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let view = NSHostingView(rootView: content())
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: NSHostingView<Content>, context: Context) {
        view.rootView = content()
    }
}

/// What the user typed, as a URL: bare hosts get a scheme (http for local dev servers, so
/// "localhost:3000" and ":3000" work), anything that isn't an address is a search.
func resolveAddress(_ raw: String) -> URL? {
    let text = raw.trimmingCharacters(in: .whitespaces)
    guard !text.isEmpty else { return nil }
    if text.contains("://") { return URL(string: text) }
    if text.hasPrefix(":"), let port = Int(text.dropFirst()) { return URL(string: "http://localhost:\(port)") }
    let local = text.hasPrefix("localhost") || text.hasPrefix("127.0.0.1") || text.hasPrefix("0.0.0.0")
    let looksLikeAddress = !text.contains(" ") && (text.contains(".") || local || text.contains(":"))
    if looksLikeAddress { return URL(string: (local ? "http://" : "https://") + text) }
    var search = URLComponents(string: "https://www.google.com/search")
    search?.queryItems = [URLQueryItem(name: "q", value: text)]
    return search?.url
}
