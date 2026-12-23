import CefSwiftUI
import Foundation

/// What Tako and the cloud browsers' process (Sources/TakoBrowser) say to each other: one JSON line
/// each, over the process's stdin and stdout, which nobody else holds an end of. Pictures of the
/// pages go beside it, over a Mach port (SurfacePort.h).
enum BrowserWire {
    /// The first line Tako sends.
    struct Start: Codable {
        /// The name of the port Tako takes pictures on.
        var pictures: String
        /// A folder of the process's own, gone when it ends.
        var folder: String
        var devToolsPort: Int
        /// Tako.app, whose Chromium framework and helpers it uses.
        var app: String
    }

    /// `page` is Tako's number for it.
    struct ToBrowser: Codable {
        var page = 0
        var command: Command
    }

    struct FromBrowser: Codable {
        var page = 0
        var event: Event
    }

    enum Command: Codable {
        /// Opens the page behind the proxy on this port. Pages with the same one share a profile.
        case open(address: String, proxyPort: UInt16, frame: Frame)
        case close
        /// The profile behind this proxy is no longer needed: what was signed in to there goes.
        case forget(proxyPort: UInt16)
        /// Answered with `alive`.
        case areYouThere

        case load(String), back, forward, reload(fresh: Bool), stop
        case find(String, forward: Bool)
        case zoom(Double)
        case edit(Edit)

        case frame(Frame)
        /// `isShown`: somebody can see it, so pictures are wanted. `isUsed`: an agent is at work on it,
        /// so it must run as if it were seen.
        case attention(isShown: Bool, isUsed: Bool)
        case repaint
        case focus(Bool)
        case move(x: Double, y: Double, modifiers: UInt32, leaving: Bool)
        case button(Button, isDown: Bool, x: Double, y: Double, clicks: Int, modifiers: UInt32)
        case wheel(x: Double, y: Double, dx: Double, dy: Double, modifiers: UInt32)
        case key(Key)

        case compose(String, selection: Span, replacing: Span?)
        case commit(String, replacing: Span?)
        case finishComposing(keepSelection: Bool), cancelComposing
        /// The answer to `menu`: the command chosen, if any.
        case chose(Int?)
    }

    enum Event: Codable {
        case ready, alive
        /// Chromium didn't start.
        case failed(String)

        case state(CefPageState, zoom: Double)
        case loaded(url: String, status: Int?, code: Int?, error: String?)
        /// The page's own process ended.
        case crashed(byGuard: Bool)
        /// The page closed, or was never opened.
        case closed
        case refusedDownload(String)

        case cursor(Cursor)
        /// A list opened over the page (nil: closed).
        case dropdown(Box?)
        case composing(Span, characters: [Box])
        case selection(Span)
        case menu([CefMenuItem], x: Double, y: Double)
    }

    enum Button: String, Codable { case left, middle, right }
    enum Edit: String, Codable { case copy, cut, paste, pastePlain, delete, selectAll, undo, redo }
    enum Cursor: String, Codable, CaseIterable {
        case pointer, hand, text, crosshair, wait, help, move, notAllowed, grab, grabbing, columns, rows, leftRight, upDown, zoomIn, zoomOut, none, other
    }

    /// Where the page shows, in points; the screen's origin is its top left.
    struct Frame: Codable, Equatable {
        var width = 800.0, height = 600.0, scale = 2.0
        var screenX = 0.0, screenY = 0.0
        var screenWidth = 1440.0, screenHeight = 900.0
    }

    struct Box: Codable, Equatable { var x: Double, y: Double, width: Double, height: Double }

    struct Span: Codable, Equatable {
        var location: Int, length: Int

        init(_ range: NSRange) { (location, length) = (range.location == NSNotFound ? -1 : range.location, range.length) }
        var range: NSRange { NSRange(location: location < 0 ? NSNotFound : location, length: max(0, length)) }
    }

    struct Key: Codable, Equatable {
        enum Kind: String, Codable { case down, up, character }
        var kind: Kind
        var modifiers: UInt32, windowsCode: Int32, nativeCode: Int32
        var character: UInt16, plainCharacter: UInt16
        /// The editing commands macOS makes of it, where Chromium knows none by itself.
        var commands: [String] = []
    }

    /// The part of a page a picture is of.
    enum Part { static let page: UInt32 = 0, dropdown: UInt32 = 1 }

    /// How long a line may be. Tako's are short, but for what the user types or pastes into the
    /// address bar; the other way a page chooses, so its process cuts what it passes on.
    static let longestLine = 1 << 20
    /// The longest address or title passed on.
    static let longestAddress = 65_536, longestText = 1000

    static func line(_ message: some Encodable) -> Data {
        // Nothing in the messages can fail to encode but a number that isn't one.
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "0", negativeInfinity: "0", nan: "0")
        return ((try? encoder.encode(message)) ?? Data()) + Data("\n".utf8)
    }
}

extension CefMenuItem {
    /// Without separators that separate nothing.
    static func tidied(_ items: [CefMenuItem]) -> [CefMenuItem] {
        var tidy: [CefMenuItem] = []
        for item in items where !item.isSeparator || tidy.last?.isSeparator == false { tidy.append(item) }
        if tidy.last?.isSeparator == true { tidy.removeLast() }
        return tidy
    }
}
