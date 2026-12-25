import Foundation

/// `ht doctor`'s cloud lines: from Tako's own files and the Keychain's index alone, so asking
/// costs nothing, starts nothing and never raises the Keychain's "allow access" dialog.
enum CloudDoctor {
    struct Facts {
        var now = Date()
        var limits = BoxLimits()
        /// By project key; nil when the file can't be read.
        var records: [String: BoxRecord]? = [:]
        var ledger: BoxLedger? = BoxLedger()
        var hasBoatKey = false
        var hasSSHKey = false
        var hasClaudeToken = false
        var sharesCodex = false
        var sharesGitHub = false
        var hasMosh = false
        var times = StartTimes()
    }

    /// Nil while cloud isn't set up or used: nothing to report on.
    static func gather(directory: URL = CloudSessions.directory, now: Date = Date()) -> Facts? {
        var facts = Facts(now: now, limits: .current)
        facts.hasBoatKey = Vault.has(Vault.boatService)
        let used = FileManager.default.fileExists(atPath: directory.appendingPathComponent(CloudFile.boxes).path)
        guard facts.hasBoatKey || used || CloudSettings.anyCloud else { return nil }
        facts.records = try? CloudFile.read(directory.appendingPathComponent(CloudFile.boxes), empty: [:])
        facts.ledger = try? CloudFile.read(directory.appendingPathComponent(CloudFile.usage), empty: BoxLedger())
        facts.times = (try? CloudFile.read(directory.appendingPathComponent(StartTimes.file), empty: StartTimes())) ?? StartTimes()
        facts.hasSSHKey = BoxSSHKey().state == .ready
        facts.hasClaudeToken = CloudSettings.usesClaudeToken && Vault.has(Vault.claudeTokenService)
        facts.sharesGitHub = CloudSettings.sharesGitHub
        facts.sharesCodex = SignInGrants().sharesAny(.codex)
        facts.hasMosh = ["/opt/homebrew/bin/mosh", "/usr/local/bin/mosh"].contains { FileManager.default.isExecutableFile(atPath: $0) }
        return facts
    }

    static func lines(_ facts: Facts) -> [String] {
        [setup(facts), signIns(facts), money(facts)] + (facts.times.line.map { [line(true, $0)] } ?? []) + golden(facts) + boxes(facts)
    }

    private static func line(_ ok: Bool, _ text: String) -> String { (ok ? "✓ " : "! ") + "cloud: " + text }

    private static func setup(_ facts: Facts) -> String {
        var missing: [String] = []
        if !facts.hasBoatKey { missing.append("no boat API key") }
        if !facts.hasSSHKey { missing.append("no SSH key pair at \(abbreviateHome(CloudTransport.keyPath))") }
        guard missing.isEmpty else { return line(false, missing.joined(separator: "; ") + ". No box can start. " + CloudSettings.setupHint) }
        return line(true, facts.hasMosh ? "boat key, SSH key and mosh are there" : "boat key and SSH key are there; no mosh on this Mac, so panes use ssh (brew install mosh)")
    }

    private static func signIns(_ facts: Facts) -> String {
        line(true, "boxes get " + (facts.hasClaudeToken ? "your Claude token" : "no Claude sign-in: it signs in on each box after it starts")
            + (facts.sharesCodex ? ", a short-lived Codex token" : "")
            + (facts.sharesGitHub ? " and your GitHub sign-in" : "; not your GitHub sign-in"))
    }

    private static func money(_ facts: Facts) -> String {
        guard let ledger = facts.ledger else { return line(false, "usage.json can't be read, so Tako starts no box. Fix or delete it and restart Tako") }
        let spent = ledger.spentToday(now: facts.now)
        let open = ledger.runs.filter { $0.isOpen(at: facts.now) }.count
        let text = "about \(CloudSettings.dollars(spent)) of \(CloudSettings.dollars(facts.limits.dailyDollars)) used today, "
            + (open == 0 ? "no box running" : "\(open) box\(open == 1 ? "" : "es") running")
        return line(spent < facts.limits.dailyDollars, text)
    }

    /// The prepared box, which belongs to no project.
    private static func golden(_ facts: Facts) -> [String] {
        guard let record = facts.records?[GoldenBox.project.key], let state = record.golden else { return [] }
        if let unfit = state.unfit { return [line(false, "the base box \(record.boxID) isn't used, so new boxes are set up from scratch: \(unfit)")] }
        return [line(true, "new projects' boxes are copied from the stopped base box \(record.boxID)")]
    }

    private static func boxes(_ facts: Facts) -> [String] {
        guard let records = facts.records else { return [line(false, "boxes.json can't be read, so Tako starts no box. Fix or delete it and restart Tako")] }
        return records.filter { $0.key != GoldenBox.project.key }.values.sorted { $0.boxID < $1.boxID }.compactMap { record in
            if record.expired == true { return line(false, "box \(record.boxID): its disk is gone. Opening its project offers a new one") }
            guard let work = record.work, !work.isEmpty else { return nil }
            let left = record.stoppedAt.map { BoxManager.diskKeptDays - Int(facts.now.timeIntervalSince($0) / 86_400) }
            guard let left, left <= 5 else { return line(true, "box \(record.boxID) holds \(work.summary)") }
            let when = left > 0 ? "boat may delete its disk in \(left) day\(left == 1 ? "" : "s")" : "boat may have deleted its disk"
            return line(false, "box \(record.boxID) holds \(work.summary), and \(when). Open the project and push it")
        }
    }
}
