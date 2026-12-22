import Foundation

/// Where a cloud agent's work stands, asked over the box's open link: one command on the connection
/// that is there anyway, when a result is due and never on a timer.
enum BoxWorkFacts {
    /// A file list is a hint for the parent, not a transfer.
    static let mostFiles = 200

    /// `folder` is relative to the clone. Nil when a name could mean something to the shell.
    static func script(project: String, folder: String, base: String?) -> String? {
        let parts = [project] + folder.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ CloudTransport.isSafePathPart($0) }) else { return nil }
        let base = base.flatMap { CloudTransport.isSafeRef($0) ? $0 : nil } ?? ""
        return #"""
        cd "$HOME/work/\#(parts.joined(separator: "/"))" 2>/dev/null || exit 3
        export GIT_OPTIONAL_LOCKS=0
        echo "branch $(git rev-parse --abbrev-ref HEAD)"
        echo "unpushed $(git rev-list --count HEAD --not --remotes)"
        echo "uncommitted $(git status --porcelain | grep -c .)"
        b=''
        for r in 'origin/\#(base)' origin/HEAD; do
          b=$(git merge-base HEAD "$r" 2>/dev/null) && [ -n "$b" ] && break
        done
        [ -n "$b" ] || exit 0
        { git -c core.quotePath=false diff --name-only "$b"; git -c core.quotePath=false ls-files --others --exclude-standard; } | sort -u | awk '
          NR <= \#(mostFiles) { print "file " $0 } END { print "files " NR }'
        """#
    }

    /// A box may answer anything: what isn't understood is left out, and names become plain text.
    static func parse(_ output: String) -> WorkFacts? {
        var facts = WorkFacts(isOnBox: true)
        var files: [String] = []
        for line in output.split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let value = String(BoxText.printable(String(line[line.index(after: space)...])).prefix(300))
            switch line[..<space] {
            case "branch" where !value.isEmpty: facts.branch = value == "HEAD" ? nil : value
            case "unpushed": facts.unpushed = Int(value).flatMap { $0 >= 0 ? $0 : nil }
            case "uncommitted": facts.uncommitted = Int(value).flatMap { $0 >= 0 ? $0 : nil }
            case "file" where files.count < mostFiles: files.append(value)
            case "files":
                facts.files = files
                facts.fileCount = Int(value).map { max($0, files.count) }
            default: continue
            }
        }
        return facts.unpushed == nil ? nil : facts
    }
}

extension CloudSessions {
    /// Nil while the box can't be asked: it stopped, or the link is down.
    func workFacts(for spec: LaunchSpec) async -> WorkFacts? {
        guard let (link, plan) = openLink(of: spec.id),
              let script = BoxWorkFacts.script(project: plan.projectName, folder: CloudTransport.worktreeFolder(for: spec) ?? plan.remoteDir, base: spec.baseBranch),
              let output = await link.ask(script, within: 15) else { return nil }
        return BoxWorkFacts.parse(output)
    }
}
