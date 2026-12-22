import Foundation

/// Where server_logs cursors stopped reading. A terminal's scrollback has no line numbers, so a
/// cursor stands for every line that was kept then: what comes after them is what's new. Naming
/// only the last few lines isn't enough, since a log that repeats itself (health checks) shows
/// those same lines again below a new error, which then looked already read.
struct LogMarks {
    private struct Mark {
        let session: UUID
        /// Hashes, so 2,000 lines cost 16 KB and none of the log's text is held.
        let lines: [Int]
    }

    static let cap = 48

    private var marks: [String: Mark] = [:]
    private var order: [String] = []
    private var count = 0
    /// Cursors from before a restart name nothing now; without this they could name another read.
    private let run = String(UInt16.random(in: 0x1000...0xffff), radix: 16)

    /// The cursor after `lines`, everything `session` keeps now.
    mutating func add(_ lines: [String], of session: UUID) -> String {
        count += 1
        let cursor = "\(run)-\(count)"
        marks[cursor] = Mark(session: session, lines: lines.map(\.hashValue))
        order.append(cursor)
        if order.count > Self.cap { marks[order.removeFirst()] = nil }
        return cursor
    }

    /// The lines printed since `cursor`, or nil when that can't be told.
    func newer(than cursor: String, in lines: [String], of session: UUID) -> [String]? {
        guard let mark = marks[cursor], mark.session == session,
              let start = LogTail.firstNew(in: lines.map(\.hashValue), after: mark.lines) else { return nil }
        return Array(lines[start...])
    }
}

extension LogTail {
    /// Where `new` goes on past `old`, two reads of the same scrolling window: `new` starts with
    /// what is left of `old` once lines scrolled off its top. The longest such overlap wins. The
    /// last lines may have been redrawn (a progress bar), so up to two are allowed to differ and
    /// count as new. Nil when the two share nothing: cleared, reflowed, or scrolled past.
    static func firstNew<Line: Equatable>(in new: [Line], after old: [Line]) -> Int? {
        guard !old.isEmpty else { return 0 }
        for redrawn in 0...min(2, old.count - 1) {
            let kept = old.dropLast(redrawn)
            // Fewer lines in common than this could be chance.
            let least = min(3, kept.count)
            for dropped in 0...(kept.count - least) {
                let rest = kept.dropFirst(dropped)
                if rest.count <= new.count, rest.elementsEqual(new.prefix(rest.count)) { return rest.count }
            }
        }
        return nil
    }
}

/// A pattern whose search used up its time.
struct PatternTooSlow: Error {
    static let advice = "that pattern takes too long to match; use a simpler one, without nested repeats like (a+)+"
}

extension LogTail {
    /// The lines `regex` matches, giving up once the search has used `budget` seconds of this
    /// thread's time: a pattern like `(a+)+$` can otherwise run for years on one line.
    static func matching(_ regex: NSRegularExpression, in lines: [String], budget: TimeInterval) throws -> [String] {
        let limit = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + UInt64(budget * 1_000_000_000)
        var tooSlow = false
        let hits = try lines.filter { line in
            var found = false
            // With reportProgress the block also runs during one long match, which is when to stop it.
            regex.enumerateMatches(in: line, options: .reportProgress, range: NSRange(line.startIndex..., in: line)) { match, _, stop in
                found = match != nil
                tooSlow = !found && clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) > limit
                if found || tooSlow { stop.pointee = true }
            }
            if tooSlow || clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) > limit { throw PatternTooSlow() }
            return found
        }
        return hits
    }

    /// Whether `regex(_:)` had to take `pattern` as plain text.
    static func isPlainText(_ pattern: String) -> Bool {
        (try? NSRegularExpression(pattern: pattern)) == nil
    }
}
