import Foundation

/// What the user typed for an agent that couldn't take it yet: it was moving, asleep or waking.
/// One file for each, there until the text is in the prompt, so a crash of Tako doesn't lose it.
/// Only the user may read it: it can be anything they type to an agent.
enum KeptText {
    /// Whole or not at all. An empty text takes the file away.
    static func write(_ text: String, to file: URL) throws {
        let fm = FileManager.default
        guard !text.isEmpty else {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        try CloudSettings.makePrivateFolder(file.deletingLastPathComponent())
        let new = file.appendingPathExtension("new")
        // With its rights from the start, unlike `Data.write`.
        try? fm.removeItem(at: new)
        guard fm.createFile(atPath: new.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]), rename(new.path, file.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
    }
}

extension SessionStore {
    private func typedFile(_ id: UUID) -> URL { stateDirectory.appendingPathComponent("typed/\(id.uuidString).txt") }

    func keepTyped(_ text: String, of session: TerminalSession) {
        guard mayPersist, !session.isChromeHelper else { return }
        let file = typedFile(session.id), label = session.label
        Self.persistQueue.async {
            do { try KeptText.write(text, to: file) } catch {
                EventLog.record("error", session: label, "couldn't keep what was typed on disk: \(error)")
            }
        }
    }

    /// The session is back, and what the last run still kept for it with it.
    func restoreTyped(_ session: TerminalSession) {
        guard mayPersist, let text = try? String(contentsOf: typedFile(session.id), encoding: .utf8), !text.isEmpty else { return }
        session.restoreTyped(text)
    }
}
