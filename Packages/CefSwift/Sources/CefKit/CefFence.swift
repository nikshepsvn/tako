import CCef
import Foundation

/// Tako patch: what makes a profile *fenced*. Every connection its pages make, whatever makes it
/// (documents, redirects, subresources, workers, sockets), goes through one SOCKS5 proxy on this
/// machine, which also looks the names up; nothing goes around it. Pages load over the web's own
/// schemes only: no files, no app schemes.
///
/// The rules are preferences of the request context, which exist once CEF has set it up, so the
/// profile must be prepared before a browser uses it. One that isn't, or whose rules didn't take,
/// has no context to give, and a browser is then not created at all (CefBrowser).
final class CefFence: @unchecked Sendable {
    static let schemes: Set<String> = ["http", "https", "ws", "wss", "data", "blob", "about", "devtools"]

    let proxyPort: UInt16
    /// Written once on CEF's UI thread, which is main.
    @MainActor private(set) var outcome: Bool?
    @MainActor private var waiting: [CheckedContinuation<Bool, Never>] = []
    /// Refuses the request it is asked about. Made once, handed out on CEF's IO thread.
    nonisolated(unsafe) private var refusal: UnsafeMutablePointer<cef_resource_request_handler_t>?

    init(proxyPort: UInt16) {
        self.proxyPort = proxyPort
        let handler = cefAllocate(cef_resource_request_handler_t.self, owner: Refusal())
        handler.pointee.on_before_resource_load = { _, browser, frame, request, callback in
            cefRelease(browser.map(UnsafeMutableRawPointer.init))
            cefRelease(frame.map(UnsafeMutableRawPointer.init))
            cefRelease(request.map(UnsafeMutableRawPointer.init))
            cefRelease(callback.map(UnsafeMutableRawPointer.init))
            return RV_CANCEL
        }
        refusal = handler
    }

    deinit { cefRelease(refusal.map(UnsafeMutableRawPointer.init)) }

    private final class Refusal {}

    /// The handler to create the context with; the reference passes to CEF.
    func makeHandler() -> UnsafeMutablePointer<cef_request_context_handler_t> {
        let handler = cefAllocate(cef_request_context_handler_t.self, owner: self)
        handler.pointee.on_request_context_initialized = { handlerSelf, context in
            let fence = cefOwner(CefFence.self, handlerSelf.map(UnsafeMutableRawPointer.init))
            nonisolated(unsafe) let context = context
            MainActor.assumeIsolated {
                fence?.finish(context.map { fence?.setRules($0) ?? false } ?? false)
            }
            cefRelease(context.map(UnsafeMutableRawPointer.init))
        }
        handler.pointee.get_resource_request_handler = { handlerSelf, browser, frame, request, _, _, _, _ in
            cefRelease(browser.map(UnsafeMutableRawPointer.init))
            cefRelease(frame.map(UnsafeMutableRawPointer.init))
            guard let request else { return nil }
            let address = CefStringUtil.takingUserFree(request.pointee.get_url?(request)) ?? ""
            cefRelease(UnsafeMutableRawPointer(request))
            guard !CefFence.allows(address), let refusal = cefOwner(CefFence.self, handlerSelf.map(UnsafeMutableRawPointer.init))?.refusal else { return nil }
            cefAddRef(UnsafeMutableRawPointer(refusal))
            return refusal
        }
        return handler
    }

    static func allows(_ address: String) -> Bool {
        address.firstIndex(of: ":").map { schemes.contains(address[..<$0].lowercased()) } ?? false
    }

    @MainActor func wait() async -> Bool {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiting.append($0) }
    }

    @MainActor func finish(_ ok: Bool) {
        guard outcome == nil else { return }
        outcome = ok
        waiting.forEach { $0.resume(returning: ok) }
        waiting = []
    }

    // MARK: - Rules

    @MainActor private func setRules(_ context: UnsafeMutablePointer<cef_request_context_t>) -> Bool {
        let server = "socks5://127.0.0.1:\(proxyPort)"
        // "<-loopback>" takes back Chromium's rule that localhost never goes through a proxy.
        let proxy = ["mode": "fixed_servers", "server": server, "bypass_list": "<-loopback>"]
        guard set(context, "proxy", { value in
            guard let dictionary = cef_dictionary_value_create() else { return false }
            for (key, text) in proxy {
                _ = CefStringUtil.withCefString(key) { key in CefStringUtil.withCefString(text) { dictionary.pointee.set_string?(dictionary, key, $0) } }
            }
            return value.pointee.set_dictionary?(value, dictionary) == 1
        }), readsBack(context, proxy) else { return false }
        // WebRTC sends UDP, which no SOCKS proxy here carries; and nothing is looked up or
        // connected to ahead of time.
        let rules = set(context, "webrtc.ip_handling_policy") { value in
            CefStringUtil.withCefString("disable_non_proxied_udp") { value.pointee.set_string?(value, $0) } == 1
        } && set(context, "net.network_prediction_options") { $0.pointee.set_int?($0, 2) == 1 }
            // The print panel is modal: a page that calls print() would hold up the whole app, and
            // offer the user's printers.
            && set(context, "printing.enabled") { $0.pointee.set_bool?($0, 0) == 1 }
        guard rules else { return false }
        // The clipboard is the user's. (Chromium has no default to set for "sanitized" writes, and
        // crashes when asked to; Tako stops those in the page.)
        context.pointee.set_content_setting?(context, nil, nil, CEF_CONTENT_SETTING_TYPE_CLIPBOARD_READ_WRITE, CEF_CONTENT_SETTING_VALUE_BLOCK)
        return true
    }

    @MainActor private func set(_ context: UnsafeMutablePointer<cef_request_context_t>, _ name: String,
                                _ fill: (UnsafeMutablePointer<cef_value_t>) -> Bool) -> Bool {
        guard let value = cef_value_create() else { return false }
        guard fill(value) else {
            cefRelease(UnsafeMutableRawPointer(value))
            return false
        }
        var error = cef_string_t()
        defer { ccef_string_clear(&error) }
        let manager = UnsafeMutableRawPointer(context).assumingMemoryBound(to: cef_preference_manager_t.self)
        // The value's reference passes to CEF.
        let done = CefStringUtil.withCefString(name) { manager.pointee.set_preference?(manager, $0, value, &error) } == 1
        if !done { NSLog("CefSwift: the fenced profile's %@ was refused: %@", name, CefStringUtil.string(from: error)) }
        return done
    }

    @MainActor private func readsBack(_ context: UnsafeMutablePointer<cef_request_context_t>, _ proxy: [String: String]) -> Bool {
        let manager = UnsafeMutableRawPointer(context).assumingMemoryBound(to: cef_preference_manager_t.self)
        guard let value = CefStringUtil.withCefString("proxy", { manager.pointee.get_preference?(manager, $0) }) else { return false }
        defer { cefRelease(UnsafeMutableRawPointer(value)) }
        guard let dictionary = value.pointee.get_dictionary?(value) else { return false }
        defer { cefRelease(UnsafeMutableRawPointer(dictionary)) }
        return proxy.allSatisfy { key, text in
            CefStringUtil.withCefString(key) { CefStringUtil.takingUserFree(dictionary.pointee.get_string?(dictionary, $0)) } == text
        }
    }
}
