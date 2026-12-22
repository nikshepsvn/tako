import AppKit
import CryptoKit
import WebKit

/// A dev server's page in a native window next to its terminal: reload, back, open in browser.
@MainActor
final class PreviewWindowController: NSWindowController, NSToolbarDelegate, WKNavigationDelegate {
    private let webView: WKWebView
    /// By address: a port can lead to a box now and to this Mac later.
    private static var open: [URL: PreviewWindowController] = [:]

    static func show(port: Int) {
        let server = DevServer(port: port)
        guard let address = server.url else { return }
        if let existing = open[address] {
            existing.showWindow(nil)
            existing.webView.reload()
            return
        }
        let controller = PreviewWindowController(server: server, address: address)
        open[address] = controller
        controller.showWindow(nil)
    }

    private let server: DevServer

    private init(server: DevServer, address: URL) {
        self.server = server
        let configuration = WKWebViewConfiguration()
        // Pages from a box keep their cookies and storage apart from this Mac's own dev servers,
        // which share `localhost` with them here.
        if let box = server.box { configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: PreviewWindowController.storeID(box.host)) }
        webView = WKWebView(frame: .zero, configuration: configuration)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "\(address.host() ?? "localhost"):\(server.port)"
        window.toolbarStyle = .unifiedCompact
        super.init(window: window)
        window.contentView = webView
        webView.navigationDelegate = self
        let toolbar = NSToolbar(identifier: "Preview")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.setFrameAutosaveName("TakoPreview")
        window.center()
        if let url = URL(string: "http://localhost:\(server.port)") { webView.load(URLRequest(url: url)) }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { PreviewWindowController.open[address] = nil }
        }
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            window?.subtitle = webView.title ?? ""
        }
    }

    @objc private func reload(_ sender: Any?) { webView.reload() }
    @objc private func goBack(_ sender: Any?) { webView.goBack() }
    @objc private func openExternally(_ sender: Any?) {
        if let url = webView.url { server.openOutside(url) }
    }

    /// The same store for the same project's box every time.
    private static func storeID(_ host: String) -> UUID {
        SHA256.hash(data: Data(host.utf8)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    private static let back = NSToolbarItem.Identifier("back")
    private static let reloadID = NSToolbarItem.Identifier("reload")
    private static let external = NSToolbarItem.Identifier("external")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.back, Self.reloadID, .flexibleSpace, Self.external]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.isBordered = true
        item.target = self
        switch identifier {
        case Self.back:
            item.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
            item.action = #selector(goBack(_:))
        case Self.reloadID:
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload")
            item.action = #selector(reload(_:))
        case Self.external:
            item.image = NSImage(systemSymbolName: "safari", accessibilityDescription: "Open in Browser")
            item.action = #selector(openExternally(_:))
        default:
            return nil
        }
        return item
    }
}
