import AppKit
import Carbon
import CefSwiftUI
import Darwin
@testable import Tako

/// Waits until `done`, for at most so long. The seconds it took, or nil.
@MainActor @discardableResult
func until(_ limit: Double, _ done: () -> Bool) async -> Double? {
    let start = Date()
    while !done() {
        if Date().timeIntervalSince(start) > limit { return nil }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return Date().timeIntervalSince(start)
}

/// How long the main thread, Tako's as far as this goes, is ever held up while it runs.
@MainActor
final class Hold {
    private(set) var longest = 0.0
    private var last = Date(), ticker: Timer?

    init() {
        let ticker = Timer(timeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.longest = max(self.longest, Date().timeIntervalSince(self.last))
                self.last = Date()
            }
        }
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
    }

    func end() -> Double {
        ticker?.invalidate()
        return longest
    }
}

func rest(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

/// The window, and the user's hands.
@MainActor
final class Stage {
    let window: NSWindow
    let out: URL

    /// A runner's screen is 768 points high, and a window that doesn't fit is cut.
    nonisolated static let size = CGSize(width: 1000, height: 640)

    init(out: URL, size: CGSize = Stage.size) {
        self.out = out
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 60, y: 60), size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "BrowserLive"
        window.isReleasedWhenClosed = false
        // As Tako's (MainWindowController).
        window.appearance = NSAppearance(named: .darkAqua)
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Tako's, as far as editing goes (MainMenu.editMenu).
    static func editMenu() -> NSMenu {
        let main = NSMenu(), edit = NSMenu(title: "Edit"), item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(NSMenuItem(title: title, action: Selector(action), keyEquivalent: key))
        }
        item.submenu = edit
        main.addItem(item)
        return main
    }

    // MARK: Mouse

    func click(_ view: NSView, _ point: CGPoint, right: Bool = false) {
        mouse(view, .mouseMoved, point)
        mouse(view, right ? .rightMouseDown : .leftMouseDown, point)
        mouse(view, right ? .rightMouseUp : .leftMouseUp, point)
    }

    func mouse(_ view: NSView, _ type: NSEvent.EventType, _ point: CGPoint) {
        let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1)
        if let event { window.sendEvent(event) }
    }

    /// What a mouse's wheel sends. A trackpad's phases and momentum can't be made up.
    func wheel(_ view: NSView, by delta: Int32) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)) else { return }
        view.scrollWheel(with: event)
    }

    // MARK: Keyboard

    /// A key by its place on the keyboard; the layout chosen makes the characters of it. It goes the way
    /// of a real one: through the app's queue, which the window, the menus and the key bindings follow.
    func key(_ code: Int, _ flags: CGEventFlags = []) {
        let source = CGEventSource(stateID: .privateState)
        for isDown in [true, false] {
            guard let raw = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: isDown) else { continue }
            raw.flags = flags
            if let event = NSEvent(cgEvent: raw) { NSApp.postEvent(event, atStart: false) }
        }
    }

    static let codes: [Character: Int] = ["a": 0, "s": 1, "d": 2, "h": 4, "x": 7, "c": 8, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "i": 34, "p": 35, "l": 37, "n": 45, "w": 13, "g": 5, " ": 49]
    enum Key { static let `return` = 36, delete = 51, escape = 53, k = 40, left = 123, right = 124, down = 125, quote = 39 }

    func type(_ text: String) async {
        for character in text {
            guard let code = Self.codes[character] else { return print("FAIL the driver has no key for \(character)") }
            key(code)
            await rest(0.03)
        }
    }

    /// Chooses a layout or an input method. False when this Mac hasn't got it.
    func choose(_ id: String) async -> Bool {
        func all(_ installed: Bool) -> [TISInputSource] { TISCreateInputSourceList(nil, installed)?.takeRetainedValue() as? [TISInputSource] ?? [] }
        func name(_ source: TISInputSource, _ key: CFString) -> String {
            TISGetInputSourceProperty(source, key).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        }
        guard let source = all(true).first(where: { name($0, kTISPropertyInputSourceID) == id }) else { return false }
        // A mode can be chosen only while its input method is on too.
        let bundle = name(source, kTISPropertyBundleID)
        for part in all(true) where !bundle.isEmpty && name(part, kTISPropertyInputSourceID) == bundle { TISEnableInputSource(part) }
        TISEnableInputSource(source)
        TISSelectInputSource(source)
        await rest(1)
        return TISCopyCurrentKeyboardInputSource().map { name($0.takeRetainedValue(), kTISPropertyInputSourceID) == id } ?? false
    }

    // MARK: Pictures

    private static func picture(of window: UInt32) -> CGImage? {
        typealias Function = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { print("NOTE no screenshots here"); return nil }
        return unsafeBitCast(symbol, to: Function.self)(.null, 8, window, 1)?.takeRetainedValue()
    }

    /// The colours of a part of the window, in its own points from the bottom left, as the window server shows them.
    func pixels(_ rect: CGRect) -> [UInt32] {
        guard let image = Self.picture(of: UInt32(window.windowNumber)) else { return [] }
        let scale = CGFloat(image.width) / window.frame.width
        let part = CGRect(x: rect.minX * scale, y: CGFloat(image.height) - rect.maxY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let cut = image.cropping(to: part) else { return [] }
        var pixels = [UInt32](repeating: 0, count: cut.width * cut.height)
        let space = CGColorSpaceCreateDeviceRGB(), info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let isDrawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: cut.width, height: cut.height, bitsPerComponent: 8, bytesPerRow: cut.width * 4, space: space, bitmapInfo: info) else { return false }
            context.draw(cut, in: CGRect(x: 0, y: 0, width: cut.width, height: cut.height))
            return true
        }
        return isDrawn ? pixels : []
    }

    /// This program's own windows (a menu is one of its own), as the window server has them.
    func shoot(_ name: String) {
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
            .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }.compactMap { $0[kCGWindowNumber as String] as? UInt32 }
        for (index, number) in windows.enumerated() {
            // The menu bar's own windows are taller or wider than anything of ours, or a few points high.
            guard let image = Self.picture(of: number), image.width > 40, image.height > 40, image.width < 3000 else { continue }
            let file = out.appendingPathComponent(index == 0 ? "\(name).png" : "\(name)-\(index).png")
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
        }
    }
}

/// Says what macOS makes of a key, and when.
final class KeyProbe: NSTextView {
    private(set) var seen: [String] = []
    override func keyDown(with event: NSEvent) {
        seen.append("keyDown")
        super.keyDown(with: event)
    }
    override func doCommand(by selector: Selector) {
        seen.append(NSStringFromSelector(selector) + (NSApp.currentEvent?.type == .keyDown ? "" : " without its event"))
    }
}

extension NSView {
    func first<View: NSView>(_ type: View.Type) -> View? {
        if let found = self as? View { return found }
        for view in subviews { if let found = view.first(type) { return found } }
        return nil
    }
}

extension CefMetalHostView {
    private func part(_ index: Int) -> CALayer? { layer?.sublayers.flatMap { $0.count > index ? $0[index] : nil } }

    /// Where an open list is, in the page's points.
    var listFrame: CGRect? { part(1).flatMap { $0.isHidden || $0.contents == nil ? nil : $0.frame } }

    private var picture: IOSurface? {
        guard let contents = part(0)?.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { return nil }
        return unsafeBitCast(contents as AnyObject, to: IOSurface.self)
    }

    var pictureSize: CGSize? { picture.map { CGSize(width: $0.width, height: $0.height) } }

    /// The colour the tile shows there.
    func pixel(_ point: CGPoint) -> UInt32? {
        guard let surface = picture else { return nil }
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        let x = Int(point.x / bounds.width * CGFloat(surface.width - 1)), y = Int(point.y / bounds.height * CGFloat(surface.height - 1))
        guard (0..<surface.width).contains(x), (0..<surface.height).contains(y) else { return nil }
        return surface.baseAddress.load(fromByteOffset: y * surface.bytesPerRow + x * 4, as: UInt32.self) & 0xffffff
    }
}

/// A page as an agent's tools reach it, over Chromium's DevTools.
@MainActor
final class Wire {
    private let socket: URLSessionWebSocketTask
    private var session: String?
    private var last = 0
    private var waiting: [Int: CheckedContinuation<[String: Any], Never>] = [:]
    /// Takes nothing more off the connection, as an agent's tool that is stuck.
    var isDeaf = false

    /// Through a `gate`, as an agent's tools go, or straight to Chromium.
    init?(port: Int, gate: DevToolsGateServer? = nil, target isTarget: ([String: Any]) -> Bool) async {
        if let gate {
            guard let port = await gate.start(), let address = URL(string: "ws://127.0.0.1:\(port)/") else { return nil }
            var request = URLRequest(url: address)
            request.setValue(gate.secret, forHTTPHeaderField: DevToolsGateServer.secretHeader)
            socket = URLSession.shared.webSocketTask(with: request)
        } else {
            guard let address = await DevToolsSocket.browserAddress(port: port) else { return nil }
            socket = URLSession.shared.webSocketTask(with: address)
        }
        socket.maximumMessageSize = 64 << 20
        socket.resume()
        receive()
        let targets = await send("Target.getTargets")["targetInfos"] as? [[String: Any]] ?? []
        guard let target = targets.first(where: isTarget)?["targetId"] as? String else { return nil }
        session = await send("Target.attachToTarget", ["targetId": target, "flatten": true])["sessionId"] as? String
        guard session != nil else { return nil }
    }

    private func receive() {
        socket.receive { [weak self] result in
            guard case .success(let message) = result else { return }
            var data = Data()
            if case .string(let text) = message { data = Data(text.utf8) } else if case .data(let bytes) = message { data = bytes }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let id = reply["id"] as? Int {
                        self.waiting.removeValue(forKey: id)?.resume(returning: reply["result"] as? [String: Any] ?? ["error": "\(reply["error"] ?? "")"])
                    }
                    if !self.isDeaf { self.receive() }
                }
            }
        }
    }

    func close() { socket.cancel() }

    /// To the page, or to the browser as a whole.
    @discardableResult
    func send(_ method: String, _ parameters: [String: Any] = [:], toBrowser: Bool = false, seconds: Double = 20) async -> [String: Any] {
        last += 1
        let id = last
        var message: [String: Any] = ["id": id, "method": method, "params": parameters]
        message["sessionId"] = toBrowser ? nil : session
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return [:] }
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                MainActor.assumeIsolated { self?.waiting.removeValue(forKey: id)?.resume(returning: ["error": "no answer"]) }
            }
        }
    }

    /// What `script` gives, as text; promises are waited for.
    @discardableResult
    func run(_ script: String, seconds: Double = 20) async -> String {
        let reply = await send("Runtime.evaluate", ["expression": script, "awaitPromise": true, "returnByValue": true, "userGesture": true], seconds: seconds)
        guard let result = reply["result"] as? [String: Any] else { return "no answer" }
        return result["value"].map { "\($0)" } ?? result["description"] as? String ?? "undefined"
    }

    /// Where the middle of an element is in the tile.
    func middle(of id: String) async -> CGPoint {
        let numbers = await run("(()=>{const r=document.getElementById('\(id)').getBoundingClientRect();return (r.x+r.width/2)+' '+(r.y+r.height/2)})()").split(separator: " ").compactMap { Double($0) }
        return numbers.count == 2 ? CGPoint(x: numbers[0], y: numbers[1]) : .zero
    }
}

/// Processor time and memory of this program and everything under it.
struct Load {
    var cpu: [pid_t: UInt64] = [:]
    var memory: [pid_t: UInt64] = [:]
    var names: [pid_t: String] = [:]
    var at = Date()

    static func tree() -> [pid_t] {
        var found = [getpid()], next = 0
        while next < found.count {
            found += ProcessUsage.children(of: found[next]).filter { !found.contains($0) }
            next += 1
        }
        return found
    }

    static func now() -> Load {
        var load = Load()
        for pid in tree() {
            guard let usage = ProcessUsage.read(pid) else { continue }
            (load.cpu[pid], load.memory[pid]) = (usage.cpuNanoseconds, usage.footprint)
            let name = ProcessUsage.path(pid).map { ($0 as NSString).lastPathComponent } ?? "?"
            load.names[pid] = pid == getpid() ? "app" : name.replacingOccurrences(of: "Tako Helper", with: "helper").replacingOccurrences(of: "Tako Browser", with: "browser process")
        }
        return load
    }

    /// "3.4% of a core, 210 MB (app 1.0% 90 MB, …)" since `earlier`.
    func since(_ earlier: Load) -> String {
        let seconds = at.timeIntervalSince(earlier.at)
        var parts: [String: (Double, Double)] = [:]
        for (pid, time) in cpu {
            let percent = Double(time - min(time, earlier.cpu[pid] ?? 0)) / 1e9 / seconds * 100
            let old = parts[names[pid] ?? "?"] ?? (0, 0)
            parts[names[pid] ?? "?"] = (old.0 + percent, old.1 + Double(memory[pid] ?? 0) / 1_048_576)
        }
        let total = parts.values.reduce((0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1) }
        return String(format: "%5.1f%% of a core %4.0f MB  (", total.0, total.1)
            + parts.sorted { $0.key < $1.key }.map { String(format: "%@ %.1f%% %.0f MB", $0.key, $0.value.0, $0.value.1) }.joined(separator: ", ") + ")"
    }
}
