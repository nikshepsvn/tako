import Foundation

/// What deleting a box loses for good, as Tako last saw it.
enum BoxLoss: Equatable, Sendable {
    /// Everything was pushed when Tako looked, at this time.
    case nothingSeen(Date)
    /// The same, but the box stopped before Tako could look into folders of installed packages.
    case partlySeen(Date)
    case work(BoxWork)
    /// Tako never got to look, or git couldn't read what is there.
    case unknown
    /// boat has deleted the disk already.
    case gone
    /// The base box: nothing of the user's was ever on it.
    case base

    init(_ record: BoxRecord) {
        if record.expired == true { self = .gone }
        else if let golden = record.golden, golden.unfit == nil { self = .base }
        else if let work = record.work, work.isUnread == true, work.seen.isEmpty { self = .unknown }
        else if let work = record.work {
            self = !work.isEmpty ? .work(work) : work.isPartial == true ? .partlySeen(work.checkedAt) : .nothingSeen(work.checkedAt)
        }
        else { self = .unknown }
    }

    /// Said before the user confirms. Tako looks every five minutes and before it stops a box, so
    /// what came later isn't known.
    func sentence(now: Date) -> String {
        switch self {
        case .base: return "Nothing of yours is on it. Until Tako prepares another, new boxes are set up from scratch."
        case .gone: return "boat has deleted its disk already, so nothing more is lost."
        case .nothingSeen(let date): return "Everything on it was pushed when Tako last looked, \(elapsed(since: date, now: now)) ago. Anything newer is lost."
        case .partlySeen(let date):
            return "Everything Tako saw on it was pushed \(elapsed(since: date, now: now)) ago. It couldn't look into folders of installed packages "
                + "(node_modules and the like) before the box stopped. Anything there that wasn't pushed is lost, and so is anything newer."
        case .work(let work):
            let more = work.isUnread == true ? "Tako couldn't look at the rest, and anything there that wasn't pushed is lost too. "
                : work.isPartial == true ? "Tako didn't look into folders of installed packages (node_modules and the like), and anything there that wasn't pushed is lost too. " : ""
            return "It has \(work.seen) that exist nowhere else, as of \(elapsed(since: work.checkedAt, now: now)) ago. They are lost. \(more)To keep them, start an agent of the project and have it push."
        case .unknown: return "Tako couldn't look at what is on it. Anything that wasn't pushed is lost."
        }
    }

    /// Whether the button has to say more than "Delete".
    var isSerious: Bool {
        switch self {
        case .work, .unknown, .partlySeen: return true
        case .nothingSeen, .gone, .base: return false
        }
    }
}

/// One line of the Boxes list. Made from Tako's own records alone: opening the list asks boat nothing.
struct BoxRow: Identifiable, Equatable {
    enum State: Equatable { case running, stopped(Date?), gone }

    /// The key of the box's record.
    var id: String
    var project: String
    var boxID: String
    var state: State
    var agents: [String]
    var dollarsToday: Double
    var loss: BoxLoss
    var credentialsCleared: Bool? = nil

    /// Deleting takes the disk away under an open agent, so those are closed first.
    var mayDelete: Bool { state != .running && agents.isEmpty }

    /// Whether what isn't pushed is marked. While a box runs, the part not looked into is no news: Tako
    /// looks there when it stops the box.
    var isAtRisk: Bool {
        if case .partlySeen = loss, state == .running { return false }
        return loss.isSerious
    }

    /// Once the guaranteed period ends, only the provider knows if a disk still exists.
    func recoveryWarning(at now: Date) -> String? {
        guard isAtRisk, case .stopped(let date) = state else { return nil }
        let action = "Resume \(project) and save any unpushed work."
        guard let date else { return "Stop date unknown. " + action }
        let seconds = date.addingTimeInterval(Double(BoxManager.diskKeptDays) * 86_400).timeIntervalSince(now)
        guard seconds <= 5 * 86_400 else { return nil }
        if seconds <= 0 { return "Boat may have removed this disk. " + action }
        let days = Int(ceil(seconds / 86_400))
        return "Disk retention may end within \(days) \(days == 1 ? "day" : "days"). " + action
    }

    var stateText: String {
        switch state {
        case .running: return id == GoldenBox.project.key ? "Being prepared" : "Running"
        case .stopped: return "Stopped"
        case .gone: return "Disk deleted"
        }
    }

    var workText: String {
        switch loss {
        case .nothingSeen: return "None seen"
        case .partlySeen: return state == .running ? "None seen" : "Not fully known"
        case .work(let work): return work.summary
        case .unknown: return "Not known"
        case .gone: return "Gone"
        case .base: return "Nothing of yours"
        }
    }

    private static func name(_ key: String, _ names: [String: String]) -> String {
        if key == GoldenBox.project.key { return GoldenBox.title }
        let number = CloudProject.number(of: key)
        return (names[key] ?? names[CloudProject.projectKey(of: key)] ?? "Unnamed project") + (number > 1 ? ", box \(number)" : "")
    }

    static func rows(records: [String: BoxRecord], running: Set<String>, ledger: BoxLedger, names: [String: String],
                     agents: [String: [String]], now: Date, calendar: Calendar = .current) -> [BoxRow] {
        let midnight = calendar.startOfDay(for: now)
        return records.map { key, record in
            BoxRow(id: key, project: name(key, names), boxID: record.boxID,
                   state: running.contains(key) ? .running : record.expired == true ? .gone : .stopped(record.stoppedAt),
                   agents: agents[key] ?? [], dollarsToday: ledger.spent(box: record.boxID, since: midnight, now: now), loss: BoxLoss(record), credentialsCleared: record.credentialsCleared)
        }
        .sorted { ($0.state == .running ? 0 : 1, $0.project, $0.boxID) < ($1.state == .running ? 0 : 1, $1.project, $1.boxID) }
    }
}

/// Which project a record's key stands for: the records hold only the key, and the list has to name
/// projects whose agents are all closed.
enum BoxNames {
    static let file = "projects.json"
    private static let lock = NSLock()

    static func all(in directory: URL = CloudSessions.directory) -> [String: String] {
        (try? CloudFile.read(directory.appendingPathComponent(file), empty: [String: String]())) ?? [:]
    }

    static func note(_ project: CloudProject, in directory: URL = CloudSessions.directory) {
        lock.withLock {
            var names = all(in: directory)
            guard names[project.key] != project.name else { return }
            names[project.key] = project.name
            do { try JSONEncoder().encode(names).write(to: directory.appendingPathComponent(file), options: .atomic) } catch {
                NSLog("Tako cloud: couldn't save \(file): \(error)")
            }
        }
    }
}
