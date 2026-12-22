import CoreServices
import Foundation

/// Says whether files under a checkout may have changed, without looking at them.
protocol WorkspaceWatching: AnyObject {
    /// A number that goes up when something under `root` changes. Starts watching on the first
    /// call. Nil when the folder can't be watched, which callers must read as "may have changed".
    func changes(under root: String) -> UInt64?
    func stop(_ root: String)
}

/// The macOS file event service (FSEvents), one stream per checkout. The system keeps track of
/// changed folders anyway, so an idle checkout costs nothing. It isn't a guarantee: a program
/// that keeps a file open and appends may be reported only when it closes it, which is why
/// `WorkspaceStats` still reads everything now and then.
final class WorkspaceWatcher: WorkspaceWatching, @unchecked Sendable {
    private final class Counter: @unchecked Sendable {
        let root: String
        private let lock = NSLock()
        private var count: UInt64 = 0

        init(root: String) { self.root = root }

        var value: UInt64 { lock.lock(); defer { lock.unlock() }; return count }

        func note(_ paths: [String]) {
            guard paths.contains(where: { WorkspaceWatcher.matters($0, root: root) }) else { return }
            lock.lock()
            count += 1
            lock.unlock()
        }
    }

    /// A class, so a stream being asked right now outlives a `stop` from elsewhere.
    private final class Watch {
        let counter: Counter
        /// Nil when the system refused; not tried again until the checkout is forgotten.
        let stream: FSEventStreamRef?

        init(counter: Counter, stream: FSEventStreamRef?) {
            self.counter = counter
            self.stream = stream
        }

        deinit {
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private let queue = DispatchQueue(label: "dev.tako.workspace-watcher", qos: .utility)
    private let lock = NSLock()
    private var watches: [String: Watch] = [:]

    func changes(under root: String) -> UInt64? {
        lock.lock()
        let watch = watches[root] ?? Self.start(root, queue: queue)
        watches[root] = watch
        lock.unlock()
        guard let stream = watch.stream else { return nil }
        // Events are handed over in batches; ask for the ones still waiting.
        return withExtendedLifetime(watch) {
            FSEventStreamFlushSync(stream)
            return watch.counter.value
        }
    }

    func stop(_ root: String) {
        lock.lock()
        // Let go of outside the lock: ending a stream waits for its callbacks.
        let watch = watches.removeValue(forKey: root)
        lock.unlock()
        withExtendedLifetime(watch) {}
    }

    /// Whether a change in the folder `path` can alter what git says about `root`. Git's own
    /// folder is checked by `GitStamp` instead: it changes all the time (other worktrees,
    /// checkpoints, fetches), mostly without meaning anything here. Submodules keep their commits
    /// in it, so those count.
    static func matters(_ path: String, root: String) -> Bool {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        // Something above the checkout: the system lost track and says to look at everything.
        guard path.hasPrefix(root + "/") else { return true }
        let inside = path.dropFirst(root.count + 1)
        if inside == ".git" || inside.hasPrefix(".git/") { return inside.hasPrefix(".git/modules") }
        // Other agents' worktrees, which Tako keeps out of this checkout's status.
        return inside != ".claude/worktrees" && !inside.hasPrefix(".claude/worktrees/")
    }

    private static func start(_ root: String, queue: DispatchQueue) -> Watch {
        let counter = Counter(root: root)
        guard isLocal(root) else { return Watch(counter: counter, stream: nil) }
        // The stream keeps the counter alive for as long as it can call back.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(counter).toOpaque(), retain: { info in
            info.map { UnsafeRawPointer(Unmanaged<Counter>.fromOpaque($0).retain().toOpaque()) }
        }, release: { info in
            if let info { Unmanaged<Counter>.fromOpaque(info).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            Unmanaged<Counter>.fromOpaque(info).takeUnretainedValue().note((0..<count).map { String(cString: names[$0]) })
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               1, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else {
            return Watch(counter: counter, stream: nil)
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return Watch(counter: counter, stream: nil)
        }
        return Watch(counter: counter, stream: stream)
    }

    /// Changes another computer makes on a network volume are never reported here.
    private static func isLocal(_ path: String) -> Bool {
        var info = statfs()
        return statfs(path, &info) == 0 && info.f_flags & UInt32(MNT_LOCAL) != 0
    }
}
