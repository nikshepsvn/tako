import Foundation

/// Which terminal each agent means by a label, and how much it has sent lately. In memory: a
/// restart starts afresh.
struct AddressBook {
    /// The most one agent may send another in a minute. Two agents answering each other can
    /// otherwise go on until a usage limit stops them.
    static let perMinute = 10

    /// Sender → label → the terminal it reached under that label.
    var known: [UUID: [String: UUID]] = [:]
    private var sent: [String: [Date]] = [:]

    /// Seconds until `sender` may write to `target` again; nil when it may now, which counts.
    mutating func secondsToWait(from sender: UUID, to target: UUID, now: Date = Date()) -> Int? {
        sent = sent.mapValues { $0.filter { now.timeIntervalSince($0) < 60 } }.filter { !$0.value.isEmpty }
        let key = "\(sender)|\(target)"
        let recent = sent[key] ?? []
        if recent.count >= Self.perMinute, let oldest = recent.first {
            return max(1, Int((60 - now.timeIntervalSince(oldest)).rounded(.up)))
        }
        sent[key] = recent + [now]
        return nil
    }

    mutating func forget(_ id: UUID) { known[id] = nil }
}

/// Labels as addresses: a name one terminal had must not lead its messages to another.
extension SessionStore {
    /// How many of a terminal's earlier names stay its own while it is open.
    static let formerLabelsKept = 3

    /// Names a new or renamed terminal can't take: those in use, and the ones open terminals
    /// answered to before, since other agents may still write to them. `formerToo` is false when
    /// restoring, where each terminal gets back the name it was saved with.
    func labelsInUse(excluding id: UUID?, formerToo: Bool = true) -> Set<String> {
        let others = sessions.filter { $0.id != id }
        let former = formerToo ? others.flatMap { ($0.spec.previousLabels ?? []).suffix(Self.formerLabelsKept) } : []
        return Set(others.map(\.label) + former)
    }

    /// `label` stops leading to the terminal that had it before.
    func releaseFormerLabel(_ label: String, except id: UUID) {
        for session in sessions where session.id != id && session.spec.previousLabels?.contains(label) == true {
            session.spec.previousLabels?.removeAll { $0 == label }
        }
    }

    /// Refuses, once, a message to a label that led `sender` to another terminal before: the one it
    /// has in mind closed or was renamed, and someone else has the name now.
    func reusedLabelRefusal(_ label: String, from sender: TerminalSession, to target: TerminalSession) -> String? {
        let label = normalizeLabel(label)
        let before = addressBook.known[sender.id]?[label]
        addressBook.known[sender.id, default: [:]][label] = target.id
        guard let before, before != target.id else { return nil }
        let old = sessions.first { $0.id == before }.map { "is @\($0.label) now" } ?? "has closed"
        return "not sent: the terminal you knew as @\(label) \(old), and another terminal (\(target.kind.displayName) in "
            + "\(abbreviateHome(target.spec.workPath))) is called @\(label). Send again if you mean the new one"
    }

    /// Marks messages seen once the agent's own prompt hook shows them.
    func messagesSeen(in prompt: String, by session: TerminalSession) {
        guard prompt.contains(agentMessagePrefix) else { return }
        for message in session.recentlySubmitted where prompt.contains(message.text.prefix(200)) {
            session.recentlySubmitted.removeAll { $0.id == message.id }
            messageOutcome(message, to: session, .seen)
        }
    }

    // MARK: - Long texts

    /// The task as it goes on the CLI's command line. One over the limit is kept in a file the
    /// agent is told to read: cut short, it would read as the whole task.
    func typedTask(_ task: String, for id: UUID) -> String {
        guard task.count > MessageLimit.characters, persists,
              let path = LongText.save(task, name: "task-\(id.uuidString.prefix(8).lowercased())") else { return task }
        return "Your task is \(task.count) characters long, so it is in a file. Read all of \(path) first, then do what it says."
    }
}

/// Texts too long to type into a terminal, kept in files only the user can read.
enum LongText {
    private static var directory: URL { ControlPaths.supportDirectory.appendingPathComponent("messages") }
    private static let keepFor: TimeInterval = 14 * 24 * 3600

    /// The path `text` was saved at, or nil when it couldn't be.
    static func save(_ text: String, name: String, in folder: URL? = nil) -> String? {
        let folder = folder ?? directory
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        prune(folder)
        let url = folder.appendingPathComponent(name + ".md")
        guard files.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else { return nil }
        return url.path
    }

    private static func prune(_ folder: URL, now: Date = Date()) {
        let old = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in old where url.pathExtension == "md" {
            let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let changed, now.timeIntervalSince(changed) > keepFor { try? FileManager.default.removeItem(at: url) }
        }
    }
}
