import Darwin
import Foundation

/// Checks on text that comes from a box or from boat before it is written into a file ssh reads
/// or shown in a terminal: both turn the wrong character into an instruction.
enum BoxText {
    static func isUser(_ value: String) -> Bool { matches(value, "[A-Za-z0-9_][A-Za-z0-9._-]{0,31}") }

    /// An IPv4 or IPv6 address, or a plain host name.
    static func isHost(_ value: String) -> Bool {
        var v6 = in6_addr()
        if value.contains(":") { return matches(value, "[0-9A-Fa-f:.]+") && inet_pton(AF_INET6, value, &v6) == 1 }
        return value.count <= 253 && matches(value, "[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*")
    }

    /// "<type> <base64>" from a host key line, without its comment; nil when it is anything else.
    static func hostKey(_ value: String) -> String? {
        let line = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.contains(where: \.isNewline) else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2, matches(String(fields[0]), "[a-z0-9][a-z0-9@.-]*"), matches(String(fields[1]), "[A-Za-z0-9+/]+={0,2}") else { return nil }
        return "\(fields[0]) \(fields[1])"
    }

    /// Text for a pane: line breaks become spaces and control characters go, so an error message
    /// can't move the cursor, retitle the window or write to the clipboard.
    static func printable(_ value: String) -> String {
        let scalars = value.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            if CharacterSet.newlines.contains(scalar) || scalar == "\t" { return " " }
            return CharacterSet.controlCharacters.contains(scalar) ? nil : scalar
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// The whole of `value`: `$` alone would let a last line break through.
    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
