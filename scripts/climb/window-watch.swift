// Prints when (seconds since 1970) a process first has a real window on screen, asking the window
// server every 5 ms. measure.py uses it to check Tako's own launch timing.
//   window-watch <pid> <timeout seconds>
// Without arguments, names the display and the GPU.
import CoreGraphics
import Foundation
import Metal

if CommandLine.arguments.count < 3 {
    let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
    print("\(mode?.width ?? 0)x\(mode?.height ?? 0) points, \(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) pixels, "
        + "\(mode?.refreshRate ?? 0) Hz, GPU \(MTLCreateSystemDefaultDevice()?.name ?? "none")")
    exit(0)
}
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
