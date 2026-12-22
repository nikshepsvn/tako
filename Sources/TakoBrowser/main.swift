import AppKit
import CCefAppKit
import CefKit

// The Chromium of cloud agents' browsers, in a process of its own: what a box's page does to it, up to
// ending it, reaches neither Tako nor the user's own browsers. Tako starts it with the first cloud
// browser and ends it after the last (CloudChromium). It shows nothing itself: it paints pages into
// pictures and hands those to Tako. It lives as long as its stdin is open and Tako runs.

/// Ends this process and Chromium's helpers. Works while the main thread is stuck.
func end(_ code: Int32 = 0) -> Never {
    for child in ProcessUsage.children(of: getpid()) { kill(child, SIGKILL) }
    if let folder = OwnFolder.path { clearAway(folder) }
    _exit(code)
}

/// Chromium's own threads still write in there until the exit, and a file that comes or goes in the
/// middle of it makes a removal fail.
private func clearAway(_ folder: String) {
    for _ in 0..<50 {
        try? FileManager.default.removeItem(atPath: folder)
        guard FileManager.default.fileExists(atPath: folder) else { return }
        usleep(10_000)
    }
}

/// Set once, by the first line, before any other thread asks.
enum OwnFolder { nonisolated(unsafe) static var path: String? }

signal(SIGPIPE, SIG_IGN)
CEFApplication.install()
NSApplication.shared.setActivationPolicy(.prohibited)

// Its stdin closes when Tako ends, unless something else came to hold the other end; then this is told.
let tako = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .global(qos: .userInitiated))
tako.setEventHandler { end() }
tako.resume()
// Tako ended before that was set up.
if getppid() == 1 { end() }

let host = MainActor.assumeIsolated { BrowserHost() }
Thread.detachNewThread {
    var lines = WireLines(limit: BrowserWire.longestLine), isStarted = false
    let decoder = JSONDecoder()
    while true {
        let data = FileHandle.standardInput.availableData
        guard !data.isEmpty else { end() }
        for line in lines.read(data) {
            guard let line else { continue }
            if !isStarted {
                guard let start = try? decoder.decode(BrowserWire.Start.self, from: line) else { end(2) }
                isStarted = true
                OwnFolder.path = start.folder
                DispatchQueue.main.async { MainActor.assumeIsolated { host.start(start) } }
            } else if let message = try? decoder.decode(BrowserWire.ToBrowser.self, from: line) {
                DispatchQueue.main.async { MainActor.assumeIsolated { host.received(message) } }
            }
        }
    }
}
NSApplication.shared.run()
