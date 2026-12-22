import Foundation

/// Codex has no statusLine; it writes usage into its session log instead. After each turn the
/// log's last `token_count` event carries the context use and the account's rate-limit windows.
enum CodexUsage {
    struct Reading: Equatable {
        var contextPercent: Double?
        var limits: RateLimits?
        /// Set when Codex says a limit was hit (e.g. "primary").
        var limitReached: Bool
        /// When the CLI said so. A log's file date won't do: a copy keeps it, and any line moves it.
        var at: Date?
        /// The model and effort of the newest turn.
        var model: String?
        var effort: ReasoningEffort?
    }

    /// The newest reading in a session log's text, scanning from the end.
    static func latest(in text: Substring) -> Reading? {
        let lines = text.split(separator: "\n")
        for line in lines.reversed() where line.contains("\"token_count\"") {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = json["payload"] as? [String: Any],
                  payload["type"] as? String == "token_count" else { continue }
            var reading = reading(from: payload)
            if let turn = turnContext(in: lines) { (reading.model, reading.effort) = (turn.model, turn.effort) }
            reading.at = (json["timestamp"] as? String).flatMap(LimitStop.timestamp)
            return reading
        }
        return nil
    }

    /// Codex writes a `turn_context` as each turn starts: the model and effort it runs with. Nil
    /// when the newest turn is longer than the text.
    private static func turnContext(in lines: [Substring]) -> (model: String, effort: ReasoningEffort?)? {
        for line in lines.reversed() where line.contains("\"turn_context\"") {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  json["type"] as? String == "turn_context", let payload = json["payload"] as? [String: Any],
                  let model = payload["model"] as? String else { continue }
            return (model, (payload["effort"] as? String).map(ReasoningEffort.init(rawValue:)))
        }
        return nil
    }

    static func reading(from payload: [String: Any]) -> Reading {
        var reading = Reading(limitReached: false)
        if let info = payload["info"] as? [String: Any],
           let window = info["model_context_window"] as? Double, window > 0,
           let used = (info["last_token_usage"] as? [String: Any])?["total_tokens"] as? Double {
            reading.contextPercent = min(100, used / window * 100)
        }
        if let limits = payload["rate_limits"] as? [String: Any] {
            reading.limits = windows(limits, percent: "used_percent", resets: "resets_at", minutes: "window_minutes")
            reading.limitReached = limits["rate_limit_reached_type"] is String
        }
        return reading
    }

    /// A `RateLimitSnapshot` from the app-server: the same windows as the log's, in camelCase. Nil
    /// for a separate limit of one model or feature, which isn't the account's.
    static func limits(fromSnapshot snapshot: [String: Any]) -> RateLimits? {
        guard (snapshot["limitId"] as? String ?? "codex") == "codex" else { return nil }
        return windows(snapshot, percent: "usedPercent", resets: "resetsAt", minutes: "windowDurationMins")
    }

    /// The windows of a limit kept apart from the account's own.
    static func scoped(_ snapshot: [String: Any], name: String) -> [ScopedLimit] {
        guard let limits = windows(snapshot, percent: "usedPercent", resets: "resetsAt", minutes: "windowDurationMins") else { return [] }
        return [limits.fiveHourPercent.map { ScopedLimit(name: name, isWeekly: false, percent: $0, resets: limits.fiveHourResets) },
                limits.sevenDayPercent.map { ScopedLimit(name: name, isWeekly: true, percent: $0, resets: limits.sevenDayResets) }]
            .compactMap { $0 }
    }

    /// Windows come as primary/secondary; which is which depends on the plan, so sort them by
    /// length: up to a day is the short window, longer is the weekly one.
    private static func windows(_ limits: [String: Any], percent: String, resets: String, minutes: String) -> RateLimits? {
        var parsed = RateLimits()
        for key in ["primary", "secondary"] {
            guard let entry = limits[key] as? [String: Any], let used = entry[percent] as? Double else { continue }
            let reset = (entry[resets] as? Double).map { Date(timeIntervalSince1970: $0) }
            if (entry[minutes] as? Double ?? 0) <= 1440 {
                parsed.fiveHourPercent = used
                parsed.fiveHourResets = reset
            } else {
                parsed.sevenDayPercent = used
                parsed.sevenDayResets = reset
            }
        }
        return parsed == RateLimits() ? nil : parsed
    }

    /// The session log for a thread, under the account's `sessions/YYYY/MM/DD/`. Recent days are
    /// checked first so a lookup doesn't walk months of history.
    static func logFile(thread: String, in root: URL, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        let sessions = root.appendingPathComponent("sessions")
        let calendar = Calendar(identifier: .gregorian)
        for daysAgo in 0..<8 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let folder = sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0))
            if let match = (try? fm.contentsOfDirectory(atPath: folder.path))?.first(where: { $0.contains(thread) && $0.hasSuffix(".jsonl") }) {
                return folder.appendingPathComponent(match)
            }
        }
        guard let walker = fm.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return nil }
        for case let file as URL in walker where file.lastPathComponent.contains(thread) && file.pathExtension == "jsonl" {
            return file
        }
        return nil
    }

    /// The most recently written session log under an account's root, from the last week.
    static func newestLog(in root: URL, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        let calendar = Calendar(identifier: .gregorian)
        var newest: (url: URL, date: Date)?
        for daysAgo in 0..<7 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            let folder = root.appendingPathComponent("sessions").appendingPathComponent(
                String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0))
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                if date > (newest?.date ?? .distantPast) { newest = (file, date) }
            }
            if newest != nil { break }
        }
        return newest?.url
    }

    /// The last reading in the newest log under an account's root.
    static func newestReading(in root: URL) -> Reading? {
        newestLog(in: root).flatMap { tail(of: $0) }.flatMap { latest(in: $0) }
    }

    /// The last 256 KB of a log: token_count events are written at the end of every turn.
    static func tail(of file: URL, bytes: UInt64 = 256 * 1024) -> Substring? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: end > bytes ? end - bytes : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        // Drop the partial first line when the read started mid-file.
        if end > bytes, let newline = text.firstIndex(of: "\n") { return text[text.index(after: newline)...] }
        return text[...]
    }
}
