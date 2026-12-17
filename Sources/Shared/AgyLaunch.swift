import Foundation

/// The arguments `ht agy-launch` runs the real agy with inside a Tako terminal. agy takes one
/// `--settings` object per session (inline JSON or a file path; never saved), and a second flag
/// replaces the first rather than adding to it. So the user's own `--settings` are read and
/// Tako's keys merged into them, and agy gets a single object.
enum AgyLaunch {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case missingValue
        case unreadable(String)

        var description: String {
            switch self {
            case .missingValue: return "agy: --settings needs a value"
            case .unreadable(let value): return "agy: --settings \(value) is neither a JSON object nor a readable JSON file"
            }
        }
    }

    /// `userArguments` as given to the wrapper; `trust` is a folder this session should trust
    /// without asking (Sumi's own), added to the folders the user already trusts (`savedTrusted`),
    /// since a session's `trustedWorkspaces` replaces the saved list while it runs.
    static func arguments(_ userArguments: [String], addDirectory: String, trust: String?, savedTrusted: [String],
                          read: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) throws -> [String] {
        let (values, rest) = try splitSettings(userArguments)
        var settings: [String: Any] = [:]
        for value in values {
            try parse(value, read: read).forEach { settings[$0.key] = $0.value }
        }
        // agy's OSC 9 notifications are how Tako hears that a card waits on the user.
        settings["notifications"] = true
        if let trust {
            let given = settings["trustedWorkspaces"] as? [String] ?? []
            settings["trustedWorkspaces"] = unique(savedTrusted + given + [trust])
        }
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes])
        return ["--add-dir", addDirectory, "--settings", String(decoding: data, as: UTF8.self)] + rest
    }

    /// The `--settings` values (Go's flag syntax: one or two dashes, `=` or a separate value) and
    /// every other argument in order. Flags end at `--`.
    static func splitSettings(_ arguments: [String]) throws -> (values: [String], rest: [String]) {
        var values: [String] = [], rest: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                rest += arguments[index...]
                break
            }
            let name = argument.drop { $0 == "-" }
            let dashes = argument.count - name.count
            if (1...2).contains(dashes), name == "settings" {
                guard index + 1 < arguments.count else { throw Failure.missingValue }
                values.append(arguments[index + 1])
                index += 2
                continue
            }
            if (1...2).contains(dashes), name.hasPrefix("settings=") {
                values.append(String(name.dropFirst("settings=".count)))
            } else {
                rest.append(argument)
            }
            index += 1
        }
        return (values, rest)
    }

    /// An inline object, else a file holding one.
    private static func parse(_ value: String, read: (String) -> Data?) throws -> [String: Any] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = trimmed.hasPrefix("{") ? Data(trimmed.utf8) : read((value as NSString).expandingTildeInPath)
        guard let data, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Failure.unreadable(value)
        }
        return object
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    /// The folders the user trusts, from agy's own settings (`trustedWorkspaces`).
    static func savedTrustedWorkspaces(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        let file = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        guard let data = FileManager.default.contents(atPath: file.path),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        return settings["trustedWorkspaces"] as? [String] ?? []
    }

    /// The variable carrying the folder a session trusts up front (set for Sumi on agy).
    static let trustVariable = "HT_AGY_TRUST"
}
