import Foundation

/// The two limits a user sets in Settings › Cloud: what may be typed, and what is said when it
/// isn't taken. `BoxLimits.current` reads the same settings on every heartbeat.
enum BoxLimitInput {
    /// boat's auto-stop takes no more and no less, so a time outside it wouldn't hold.
    static let idleMinutes = BoxManager.minTTL / 60 ... BoxManager.maxTTL / 60
    /// More than anyone's boxes should cost in a day, so a missed decimal point is caught.
    static let dollars = 0.1 ... 50.0

    struct Refusal: Error, Equatable { var message: String }

    /// "2", "1.50", "$1.50" or, where that is how it's written, "1,50".
    static func parseDollars(_ text: String, locale: Locale = .current) -> Result<Double, Refusal> {
        var text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("$") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces) }
        if locale.decimalSeparator == "," { text = text.replacingOccurrences(of: ",", with: ".") }
        guard text.range(of: "\\A[0-9]{1,6}([.][0-9]{1,2})?\\z", options: .regularExpression) != nil,
              let value = Double(text), dollars.contains(value) else {
            return .failure(Refusal(message: "Give an amount from \(CloudSettings.dollars(dollars.lowerBound)) to \(CloudSettings.dollars(dollars.upperBound)) a day."))
        }
        return .success(value)
    }

    static func parseIdleMinutes(_ text: String) -> Result<Int, Refusal> {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.range(of: "\\A[0-9]{1,6}\\z", options: .regularExpression) != nil,
              let value = Int(text), idleMinutes.contains(value) else {
            return .failure(Refusal(message: "Give whole minutes from \(idleMinutes.lowerBound) to \(idleMinutes.upperBound)."))
        }
        return .success(value)
    }
}

extension BoxLimits {
    /// What a box costs and when Tako stops it, in one place for every screen that says it.
    var costSentence: String {
        let hour = BoxLedger.dollarsPerHour
        let grace = Int(BoxManager.noPaneGrace / 60)
        return "A box costs about \(String(format: "$%.3f", hour)) an hour while it runs (\(CloudSettings.dollars(hour * 24)) for a whole day), billed by boat to your account there. "
            + "Tako stops it after \(idleMinutes) minutes with no agent working, after \(silentMinutes) minutes when an agent says it works but nothing on the box moves, "
            + "\(grace) minutes after its last pane closes, and when today's boxes together reach \(CloudSettings.dollars(dailyDollars)). "
            + "A stopped box costs nothing, and boat keeps its files for at least \(BoxManager.diskKeptDays) days."
    }
}
