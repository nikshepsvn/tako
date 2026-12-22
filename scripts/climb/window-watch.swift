// Prints when (seconds since 1970) a process first has a real window on screen, asking the window
// server every 5 ms. measure.py uses it to check Tako's own launch timing.
//   window-watch <pid> <timeout seconds>
import CoreGraphics
import Foundation

let pid = Int(CommandLine.arguments[1])!
let deadline = Date().addingTimeInterval(Double(CommandLine.arguments[2])!)
while Date() < deadline {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let shown = windows.contains { window in
        guard window[kCGWindowOwnerPID as String] as? Int == pid, window[kCGWindowLayer as String] as? Int == 0,
              let bounds = window[kCGWindowBounds as String] as? [String: Double] else { return false }
        return (bounds["Width"] ?? 0) > 300 && (bounds["Height"] ?? 0) > 300
    }
    if shown { print(Date().timeIntervalSince1970); exit(0) }
    usleep(5000)
}
