import Foundation

/// The live cloud sessions and the project each belongs to. This is what opens the bridge: a
/// session that isn't here reaches nothing but the local Claude hook route (HookServer), so with
/// cloud off the bridge serves nobody. Read from the listener's threads, written on main.
enum CloudRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var projects: [UUID: String] = [:]

    static func add(_ id: UUID, project: String) { lock.withLock { projects[id] = project } }
    static func remove(_ id: UUID) { lock.withLock { projects[id] = nil } }
    static func project(of id: UUID) -> String? { lock.withLock { projects[id] } }
    /// `id` as a request names it: a UUID in any case.
    static func contains(_ id: String) -> Bool { UUID(uuidString: id).map { project(of: $0) != nil } ?? false }
}
