import Foundation

/// A box's machine, as boat sells it (docs.boat.dev/machines.md). A bigger one is always the
/// user's choice, per project, with the price beside it: nothing in Tako picks one by itself.
/// boat changes the size only while a box is stopped, so a choice counts from its next start.
enum BoxSize: String, Codable, CaseIterable, Sendable {
    case small, standard = "default", large, xlarge

    var cpus: Int {
        switch self {
        case .small: return 2
        case .standard: return 4
        case .large: return 8
        case .xlarge: return 16
        }
    }

    var gigabytes: Int { cpus * 2 }

    /// How it multiplies `BoxLedger.dollarsPerHour`.
    var multiplier: Double {
        switch self {
        case .small: return 0.5
        case .standard: return 1
        case .large: return 2
        case .xlarge: return 5.556
        }
    }

    var dollarsPerHour: Double { BoxLedger.dollarsPerHour * multiplier }

    /// boat refuses these sizes below a plan; it says so itself, and Tako then starts nothing.
    var plan: String? {
        switch self {
        case .small, .standard: return nil
        case .large: return "needs boat's $100 plan"
        case .xlarge: return "needs boat's $250 plan"
        }
    }

    var name: String {
        switch self {
        case .small: return "Small"
        case .standard: return "Default"
        case .large: return "Large"
        case .xlarge: return "Extra Large"
        }
    }

    /// "8 CPUs, 16 GB, $0.072 an hour".
    var facts: String { "\(cpus) CPUs, \(gigabytes) GB, " + String(format: "$%.3f an hour", dollarsPerHour) }

    var next: BoxSize? { Self.allCases.firstIndex(of: self).flatMap { Self.allCases.dropFirst($0 + 1).first } }
}

extension CloudSettings {
    static let sizesKey = "cloudBoxSizes"

    /// The sizes the user chose, by `CloudProject.key`; a project that isn't here has none chosen
    /// and gets boat's default.
    static var boxSizes: [String: BoxSize] {
        (UserDefaults.standard.dictionary(forKey: sizesKey) as? [String: String] ?? [:]).compactMapValues(BoxSize.init(rawValue:))
    }

    /// Kept also when it is the default: a box that is large now has to be told to shrink.
    static func setBoxSize(_ size: BoxSize, project key: String) {
        var sizes = boxSizes.mapValues(\.rawValue)
        sizes[key] = size.rawValue
        UserDefaults.standard.set(sizes, forKey: sizesKey)
    }
}
