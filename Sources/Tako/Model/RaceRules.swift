import Foundation

/// Why one racer wasn't started.
struct RaceRefusal: Error, Equatable {
    let why: String
}

/// Several agents on one task need a folder each.
enum RaceRules {
    /// Why no race can start in `folder`, or nil when each agent can have a worktree. Runs Git.
    static func refusal(folder: String) -> UserFacingError? {
        let path = expandTilde(folder)
        let why: String, fix: String
        if runGit(["-C", path, "rev-parse", "--git-dir"]) == nil {
            why = "isn't a Git repository"
            fix = "Start one agent, or run git init and commit there first."
        } else if runGit(["-C", path, "rev-parse", "--verify", "--quiet", "HEAD"]) == nil {
            why = "has no commits yet"
            fix = "Start one agent, or make a first commit there."
        } else {
            return nil
        }
        return UserFacingError(headline: "The agents weren't started.",
                               detail: "\(abbreviateHome(path)) \(why), so they would all work in that one folder and overwrite each other. \(fix)")
    }

    static func partial(started: Int, of total: Int, why: String) -> UserFacingError {
        UserFacingError(headline: started == 0 ? "The agents weren't started." : "\(started) of \(total) agents started.",
                        detail: "Each needs a folder of its own, and Tako couldn't make one: \(why).")
    }
}
