import Foundation

/// Cuts what comes over a pipe into lines, each byte looked at once. How long a line gets may be up to
/// a page, so one past the limit is thrown away as it comes, and handed on as nil.
struct WireLines {
    private var unread = Data()
    private var skipping = false
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    mutating func read(_ data: Data) -> [Data?] {
        var found: [Data?] = [], rest = data[...]
        while let end = rest.firstIndex(of: 0x0a) {
            add(rest[..<end])
            found.append(skipping ? nil : unread)
            unread = Data()
            skipping = false
            rest = rest[rest.index(after: end)...]
        }
        add(rest)
        return found
    }

    private mutating func add(_ part: Data) {
        guard !skipping else { return }
        guard unread.count + part.count <= limit else {
            skipping = true
            unread = Data()
            return
        }
        unread.append(part)
    }
}
