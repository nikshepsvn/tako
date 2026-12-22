import CCef
import Foundation

/// An isolated browsing profile — a CEF request context with its own cookies,
/// `localStorage`, cache, and HTTP state.
///
/// ```swift
/// let work = CefProfile.persistent(name: "Work")
/// let temp = CefProfile.incognito()
/// var options = CefBrowserOptions()
/// options.profile = work
/// ```
///
/// - ``default`` uses the global request context (shared with the runtime's
///   `cachePath`).
/// - ``incognito()`` is in-memory: nothing is persisted to disk.
/// - ``persistent(name:)`` stores its data under
///   `<rootCachePath>/Profiles/<name>`, isolated from other profiles.
///
/// Create profiles after ``CefRuntime/initialize(configuration:)`` succeeds.
@MainActor
public final class CefProfile {
    /// How the underlying request context is materialized.
    enum Kind: Equatable {
        case global
        case incognito
        case persistent(name: String)
        /// Tako patch: in-memory, and held to a CefFence.
        case fenced(proxyPort: UInt16)
    }

    let kind: Kind

    /// Owned +1 reference to the underlying `cef_request_context_t`, created
    /// lazily on first use. `nil` for ``default`` until first accessed.
    /// `nonisolated(unsafe)`: only mutated on the main actor; the nonisolated
    /// deinit reads it once to release, by which point no other access races.
    nonisolated(unsafe) private var raw: UnsafeMutablePointer<cef_request_context_t>?

    /// Tako patch: set for `.fenced` alone.
    private let fence: CefFence?

    private init(kind: Kind) {
        self.kind = kind
        if case .fenced(let port) = kind { fence = CefFence(proxyPort: port) } else { fence = nil }
    }

    deinit {
        if let raw {
            cefRelease(UnsafeMutableRawPointer(raw))
        }
    }

    /// The global (default) profile — shares storage with the runtime's
    /// configured cache path.
    public static var `default`: CefProfile {
        CefProfile(kind: .global)
    }

    /// A fresh in-memory profile. Cookies and storage live only in RAM and
    /// vanish when the profile is released.
    public static func incognito() -> CefProfile {
        CefProfile(kind: .incognito)
    }

    /// A named on-disk profile stored under
    /// `<rootCachePath>/Profiles/<name>`. Reusing the same `name` reuses the
    /// same storage.
    public static func persistent(name: String) -> CefProfile {
        CefProfile(kind: .persistent(name: name))
    }

    /// Tako patch: a fresh in-memory profile whose pages reach the network only through the SOCKS5
    /// proxy on this port of 127.0.0.1, and load no files. Call ``prepare()`` before a browser
    /// uses it.
    public static func fenced(proxyPort: UInt16) -> CefProfile {
        CefProfile(kind: .fenced(proxyPort: proxyPort))
    }

    /// Tako patch: sets a fenced profile's rules up. False when Chromium didn't take them all; the
    /// profile then never gets a browser. True at once for other profiles.
    public func prepare() async -> Bool {
        guard let fence else { return true }
        if raw == nil { raw = createContext() }
        guard raw != nil else { return false }
        return await fence.wait()
    }

    /// The on-disk cache path for a profile kind given a root, or `nil` for
    /// the global and incognito kinds (global = runtime cache; incognito =
    /// in-memory). Pure function, exposed for testing.
    static func cachePath(for kind: Kind, rootCachePath: URL?) -> URL? {
        switch kind {
        case .global, .incognito, .fenced:
            return nil
        case .persistent(let name):
            let safe = sanitize(name)
            return rootCachePath?
                .appendingPathComponent("Profiles", isDirectory: true)
                .appendingPathComponent(safe, isDirectory: true)
        }
    }

    /// Strips path separators and leading dots so a profile name can't escape
    /// the Profiles directory.
    static func sanitize(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let trimmed = cleaned.drop(while: { $0 == "." })
        return trimmed.isEmpty ? "Profile" : String(trimmed)
    }

    /// Returns the underlying `cef_request_context_t` to hand to CEF at
    /// browser creation. The returned pointer carries a +1 reference the
    /// caller must release (CEF consumes one ref when it stores the context).
    /// Returns `nil` for ``default`` (callers pass `nil` to use the global
    /// context implicitly).
    func makeRequestContext() -> UnsafeMutablePointer<cef_request_context_t>? {
        switch kind {
        case .global:
            return nil
        case .fenced:
            guard fence?.outcome == true, let raw else { return nil }
            cefAddRef(UnsafeMutableRawPointer(raw))
            return raw
        case .incognito, .persistent:
            if raw == nil {
                raw = createContext()
            }
            guard let raw else { return nil }
            cefAddRef(UnsafeMutableRawPointer(raw))
            return raw
        }
    }

    private func createContext() -> UnsafeMutablePointer<cef_request_context_t>? {
        var settings = cef_request_context_settings_t()
        settings.size = MemoryLayout<cef_request_context_settings_t>.stride

        let root = CefRuntime.shared.configuration?.rootCachePath
        if let path = CefProfile.cachePath(for: kind, rootCachePath: root) {
            try? FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            CefStringUtil.set(path.path, into: &settings.cache_path)
            if CefRuntime.shared.configuration?.persistSessionCookies == true {
                settings.persist_session_cookies = 1
            }
        }
        // Empty cache_path => incognito/in-memory (the CEF default).
        defer { ccef_string_clear(&settings.cache_path) }
        // Cookies/storage isolation is driven entirely by the distinct cache_path; only a fence
        // needs a handler.
        return cef_request_context_create_context(&settings, fence?.makeHandler())
    }
}
