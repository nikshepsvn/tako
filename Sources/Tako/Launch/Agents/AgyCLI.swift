import Foundation

/// What only agy's own subcommands tell: who is signed in (`agy login --status`) and the
/// account's quota (`agy usage --json`). Tako never opens agy's token files. Each call runs the
/// real binary, so callers on the main thread get the last answer and a refresh in the background.
enum AgyCLI {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var executablePath: String?
    nonisolated(unsafe) private static var email: String?
    nonisolated(unsafe) private static var emailCheckedAt = Date.distantPast
    /// The sidebar and account rows draw often; agy is asked at most this often.
    static let emailRefreshInterval: TimeInterval = 60
    /// Posted, off the main thread, when agy names someone other than it last did.
    static let signInChanged = Notification.Name("dev.tako.agy.signInChanged")

    /// The real agy on the login shell's PATH (not Tako's wrapper). Only a find is kept:
    /// agy may be installed while Tako runs, from the first-run checklist for one.
    static func executable() -> String? {
        lock.lock()
        if let known = executablePath { lock.unlock(); return known }
        lock.unlock()
        let path = InstalledAgents.loginPATH() ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        let skipped = Set([AgentIntegration.binDirectory.path, ControlPaths.legacySupportDirectory.appendingPathComponent("bin").path]
            .map { ($0 as NSString).standardizingPath })
        let found = path.split(separator: ":").map { (String($0) as NSString).standardizingPath }
            .filter { !skipped.contains($0) }
            .map { ($0 as NSString).appendingPathComponent("agy") }
            .first(where: FileManager.default.isExecutableFile(atPath:))
        lock.lock()
        if let found { executablePath = found }
        lock.unlock()
        return found
    }

    // MARK: - Sign-in

    /// The last known email; asks agy again in the background when the answer is stale.
    static func signedInEmail(now: Date = Date()) -> String? {
        lock.lock()
        let (known, stale) = (email, now.timeIntervalSince(emailCheckedAt) > emailRefreshInterval)
        lock.unlock()
        if stale { refreshSignedInEmail(now: now) }
        return known
    }

    static func refreshSignedInEmail(now: Date = Date()) {
        lock.lock()
        emailCheckedAt = now
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let output = executable().flatMap { runProcess($0, ["login", "--status"], timeout: 10) }
            let found = output.flatMap(email(fromStatus:))
            lock.lock()
            let changed = email != found
            email = found
            lock.unlock()
            if changed { NotificationCenter.default.post(name: signInChanged, object: nil) }
        }
    }

    /// "Signed in as someone@example.com (Google OAuth)." → the address. Signed out, agy exits 1.
    static func email(fromStatus output: String) -> String? {
        guard let range = output.range(of: "Signed in as ") else { return nil }
        let rest = output[range.upperBound...].prefix { !$0.isWhitespace && $0 != "(" }
        let address = rest.hasSuffix(".") ? rest.dropLast() : rest
        return address.contains("@") ? String(address) : nil
    }

    // MARK: - Models

    /// `agy models`, as it prints it. It asks the network and takes seconds; call off the main thread.
    static func modelList() -> String? {
        executable().flatMap { runProcess($0, ["models"], timeout: 40) }
    }

    // MARK: - Quota

    /// The account's quota now. Blocks for agy's round trip; call off the main thread.
    static func usageLimits() -> RateLimits? {
        guard let agy = executable(), let output = runProcess(agy, ["usage", "--json"], timeout: 15) else { return nil }
        return limits(fromUsage: Data(output.utf8))
    }

    /// agy's quota groups (Gemini models; Claude and GPT models) each have a 5-hour and a weekly
    /// window, given as the fraction remaining. Tako shows one meter per CLI, so it shows the
    /// group closest to its limit: the one that would stop the agent first.
    static func limits(fromUsage data: Data) -> RateLimits? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = json["command"] as? [String: Any], let body = command["data"] as? [String: Any],
              let groups = body["groups"] as? [[String: Any]] else { return nil }
        let readings = groups.map { (name: $0["name"] as? String ?? "Models", limits: groupLimits($0)) }
            .filter { $0.limits.fiveHourPercent != nil || $0.limits.sevenDayPercent != nil }
        var tightest = readings.max { $0.limits.highest < $1.limits.highest }?.limits
        // The accounts list shows every group.
        tightest?.scoped = readings.flatMap { name, limits in
            [limits.fiveHourPercent.map { ScopedLimit(name: name, isWeekly: false, percent: $0, resets: limits.fiveHourResets) },
             limits.sevenDayPercent.map { ScopedLimit(name: name, isWeekly: true, percent: $0, resets: limits.sevenDayResets) }].compactMap { $0 }
        }
        return tightest
    }

    private static func groupLimits(_ group: [String: Any]) -> RateLimits {
        var limits = RateLimits()
        for bucket in group["buckets"] as? [[String: Any]] ?? [] {
            guard let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
            let used = max(0, min(100, (1 - remaining) * 100))
            let resets = (bucket["reset_time"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
            switch bucket["window"] as? String {
            case "5h": (limits.fiveHourPercent, limits.fiveHourResets) = (used, resets)
            case "weekly": (limits.sevenDayPercent, limits.sevenDayResets) = (used, resets)
            default: continue
            }
        }
        return limits
    }
}
