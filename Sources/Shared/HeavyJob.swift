import Foundation

/// How a heavy job is named to whoever waits behind it.
enum HeavyJob {
    /// "npm run test" from its command line. Only the program and up to two plain words: other
    /// agents read this, and assignments, options and long arguments can hold secrets.
    static func name(_ command: [String]) -> String {
        var words = command[...]
        while let first = words.first, first.contains("=") || first == "env" || first == "/usr/bin/env" { words = words.dropFirst() }
        guard let program = words.first else { return "a command" }
        let plain = words.dropFirst().prefix { word in
            word.count <= 24 && word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "_" || $0 == ":" || $0 == "." || $0 == "/" } && !word.hasPrefix("-")
        }
        return ([(program as NSString).lastPathComponent] + plain.prefix(2)).joined(separator: " ")
    }
}
