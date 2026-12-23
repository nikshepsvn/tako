import AppKit
import CCefAppKit
import CefKit
import os

// The Chromium of cloud agents' browsers, in a process of its own: what a box's page does to it, up to
// ending it, reaches neither Tako nor the user's own browsers. Tako starts it with the first cloud
// browser and ends it after the last (CloudChromium). It shows nothing itself: it paints pages into
// pictures and hands those to Tako. It lives as long as its stdin is open and Tako runs.

/// Ends this process and Chromium's helpers. Works while the main thread is stuck.
func end(_ why: StaticString, code: Int32 = 0) -> Never {
    Logger(subsystem: "dev.tako.browser", category: "life").notice("Ending (\(code)): \(why, privacy: .public)")
    // The group Tako started it in, with helpers Chromium starts at this very moment. Who ended it on
    // purpose doesn't ask how; a code is for telling Tako, which then ends the group itself.
    if code == 0, getpgrp() == getpid() { kill(0, SIGKILL) }
    for child in ProcessUsage.children(of: getpid()) where child != OwnFolder.remover { kill(child, SIGKILL) }
    _exit(code)
}

signal(SIGPIPE, SIG_IGN)
CEFApplication.install()
NSApplication.shared.setActivationPolicy(.prohibited)

// Its stdin closes when Tako ends, unless something else came to hold the other end; then this is told.
let tako = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .global(qos: .userInitiated))
tako.setEventHandler { end("Tako ended") }
tako.resume()
// Tako ended before that was set up.
if getppid() == 1 { end("Tako ended early") }

let host = MainActor.assumeIsolated { BrowserHost() }
Thread.detachNewThread {
    var lines = WireLines(limit: BrowserWire.longestLine), isStarted = false
    let decoder = JSONDecoder()
    while true {
        let data = FileHandle.standardInput.availableData
        guard !data.isEmpty else { end("Tako closed the line") }
        for line in lines.read(data) {
            guard let line else { continue }
            if !isStarted {
                guard let start = try? decoder.decode(BrowserWire.Start.self, from: line) else { end("a first line that isn't one", code: 2) }
                guard let folder = BrowserFolder.checked(start.folder) else {
                    Logger(subsystem: "dev.tako.browser", category: "folder").error("Refused to start in \(start.folder, privacy: .private)")
                    try? FileHandle.standardOutput.write(contentsOf: BrowserWire.line(BrowserWire.FromBrowser(event: .failed("it was given a folder that isn't Tako's"))))
                    end("a folder that isn't Tako's", code: 2)
                }
                isStarted = true
                OwnFolder.removeOnceGone(folder)
                DispatchQueue.main.async { MainActor.assumeIsolated { host.start(start) } }
            } else if let message = try? decoder.decode(BrowserWire.ToBrowser.self, from: line) {
                DispatchQueue.main.async { MainActor.assumeIsolated { host.received(message) } }
            }
        }
    }
}
NSApplication.shared.run()
