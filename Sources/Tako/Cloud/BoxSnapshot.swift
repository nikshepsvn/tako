import Foundation

/// One look at a box over the bridge link: which agents' tmux sessions run, and what they do.
/// The box's own clock dates everything, so the two clocks never have to agree.
struct BoxSnapshot: Equatable, Sendable {
    struct Pane: Equatable, Sendable {
        var alive: Bool
        /// When its screen last changed, by the box's clock.
        var activity: Int
        /// CPU time its processes have used, ended children included, in 1/100 s.
        var ticks: Int
    }

    var now: Int
    /// By tmux session name.
    var panes: [String: Pane] = [:]
    /// Commits and files no remote has; only from a poll that asked for it.
    var unpushed: Int?
    var changed: Int?
    var memory: BoxMemory?
    var stashes = 0
    /// A clone or worktree there that git couldn't read, so the counts leave something out.
    var isUnread = false
    /// Folders of installed packages were passed over; `search` looks there too.
    var isPartial = false
    /// TCP ports the agents' processes listen on; nil when the box couldn't say.
    var listeners: [BoxListener]?
    /// More than any project opens; the box writes this list.
    private static let maxListeners = 256

    /// Runs on the box. A process's CPU time counts for the agent whose pane started it; when a
    /// child ends, Linux adds its time to the parent's, so the sum only grows while work is done.
    /// A listening socket is an agent's by the same tree, or by the session id in its environment
    /// when it has left the tree. `ss` names the processes of this user only, so sshd, DNS and
    /// other services are nobody's and never listed.
    /// `ht flush` sends on hooks that found no tunnel.
    static func script(work: Bool) -> String {
        #"""
        h="$HOME/.tako/bin/ht"; [ -x "$h" ] && { "$h" flush </dev/null >/dev/null 2>&1 & }
        echo "now $(date +%s)"
        l=$(ss -ltnpH 2>/dev/null) && echo listening
        { tmux list-panes -a -F 'pane #{session_name} #{pane_dead} #{window_activity} #{pane_pid}' 2>/dev/null
          printf '%s\n' "$l"
          cat "${TAKO_PROC_DIR:-/proc}"/[0-9]*/stat 2>/dev/null; } | awk -v proc="${TAKO_PROC_DIR:-/proc}" '
          function root_of(p, i) { for (i = 0; i < 64 && p > 1; i++) { if (p in root) return root[p]; p = up[p] }; return 0 }
          function session_of(pid, c, v, id) {
            c = "tr \"\\000\" \"\\n\" 2>/dev/null <\"" proc "/" pid "/environ\""; id = ""
            while ((c | getline v) > 0) if (v ~ /^HT_SESSION_ID=[0-9A-Fa-f-]+$/) id = substr(v, 15)
            close(c); return id
          }
          $1 == "pane" { if (NF == 5) { n++; name[n] = $2; dead[n] = $3; seen[n] = $4; root[$5] = n }; next }
          $1 == "LISTEN" { m++; addr[m] = $4; s = $0; while (match(s, /pid=[0-9]+/)) { who[m] = who[m] " " substr(s, RSTART + 4, RLENGTH - 4); s = substr(s, RSTART + RLENGTH) }; next }
          NF == 0 { next }
          { pid = $1; sub(/^.*\) /, ""); up[pid] = $2; used[pid] = $12 + $13 + $14 + $15 }
          END {
            for (pid in used) if (r = root_of(pid)) sum[r] += used[pid]
            for (i = 1; i <= n; i++) print "pane", name[i], dead[i], seen[i], sum[i] + 0
            for (i = 1; i <= m; i++) {
              k = split(who[i], pids, " "); r = 0; id = ""
              for (j = 1; j <= k && !r; j++) r = root_of(pids[j])
              for (j = 1; j <= k && !r && id == ""; j++) id = session_of(pids[j])
              if (r || id != "") print "port", (r ? name[r] : id), addr[i]
            }
          }'
        """# + "\n" + BoxMemory.script + (work ? "\n" + workScript : "")
    }

    /// The whole of the work, folders of installed packages included. One of those takes longer to
    /// look through than all the rest, so this is for right before a box stops: a stopped box can't be
    /// looked at, and only a stopped one is ever deleted, by the user here or after 14 days by boat.
    static let search = "echo \"now $(date +%s)\"\neverything=1\n" + workScript
    /// Seconds: what `search` may take on the box, and what a stop waits for it at most.
    static let searchLimit = 40, searchPatience = 45.0

    /// Nil when the box gave no whole answer in time.
    static func searched(_ box: String, by provider: BoxProvider,
                         pause: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) async -> BoxWork? {
        let asked = Task { () -> BoxWork? in
            guard let result = try? await provider.run(box, command: search, env: [:], stdin: nil, timeoutSeconds: searchLimit), result.succeeded else { return nil }
            return BoxSnapshot(result.stdout)?.work(at: Date())
        }
        return await Patience.value(of: asked, orAfter: { await pause(searchPatience) }) ?? nil
    }

    /// What package managers and builds fill, by the folder's name. A repository in there is a rare thing,
    /// and one that somebody works in rarer still.
    static let installed = ["node_modules", ".venv", "venv", ".tox", "target", "Pods", ".next", ".nuxt", ".gradle", ".build", "DerivedData"]

    /// Counted over every branch, stash and worktree of each clone, a worktree's own HEAD included:
    /// commits made there may be on no branch. Tako's and Claude's worktree folders are left out of
    /// the clone's status, which would list them as new files. "unread" stands for whatever git
    /// can't look at, which is never taken for nothing. A worktree whose folder was deleted has no
    /// files left to lose, and its commits still count.
    /// Then the repositories inside the clone and its worktrees, which their parent's git says little
    /// about: a submodule's commits stay behind when only the parent's are pushed, and a repository in
    /// an ignored folder is never mentioned. Not found: a bare one, and one in a folder this user can't open.
    /// Nothing here may wait for ever: the Mac gives up on a poll, but what it started would stay on
    /// the box, one more every five minutes. So git gets no input, asks nothing, runs no program the
    /// repository names, and ends after ten seconds where the box has `timeout` (Linux does). The
    /// repositories inside get five seconds together, so that the poll still ends in time, or 20 with
    /// `$everything`. Without it `installed` is passed over, and "skipped" says that there was any.
    private static let workScript = #"""
        export GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0
        limit=$(command -v timeout) && limit="$limit -k 2 10"
        for r in "$HOME"/work/*/; do
          case "$r" in *.tako-clone/) continue ;; esac
          [ -n "$(ls -A "$r" 2>/dev/null)" ] || continue
          (
            r=$(cd "$r" && pwd -P) || exit 1
            # Named outright: from a broken folder git would go up and answer for the one around it.
            of() { d="$1"; shift; $limit git -c core.fsmonitor=false -C "$d" --git-dir="$d/.git" --work-tree="$d" "$@"; }
            list=$(of "$r" worktree list --porcelain) && stashes=$(of "$r" stash list) || exit 1
            heads=$(printf '%s\n' "$list" | sed -n 's/^HEAD //p' | grep -v '^0*$')
            u=$(of "$r" rev-list --count $heads --branches --not --remotes) || exit 1
            c=$(printf '%s\n' "$list" | sed -n 's/^worktree //p' | while IFS= read -r w; do
              [ -d "$w" ] || continue
              of "$w" status --porcelain --ignore-submodules=none -- . ':(exclude).tako' ':(exclude).claude/worktrees' && continue
              late=$?
              echo unread
              # One that had to be ended is enough: the rest would take as long.
              [ "$late" -ge 124 ] && [ "$late" -ne 128 ] && break
            done)
            echo "work $u $(printf '%s\n' "$c" | grep -vx unread | grep -c .)"
            echo "stashes $(printf '%s\n' "$stashes" | grep -c .)"

            most=5; [ -z "${everything:-}" ] || most=20
            [ -z "$limit" ] || limit="${limit% *} $most"
            ends=$(($(date +%s) + most))
            in_time() { [ "$(date +%s)" -le "$ends" ]; }
            # What the repository with git folder $1 and files in $2 has; without files for a submodule.
            holds() (
              at() { $limit git -c core.fsmonitor=false -C "${2:-$1}" --git-dir="$1" --work-tree="${2:-$1}" $ask; }
              ask="rev-parse -q --verify HEAD"; head=$(at "$1" "$2")
              # 1: no commit yet.
              [ $? -le 1 ] || exit 1
              ask="rev-list --count $head --branches --not --remotes"; n=$(at "$1" "$2") || exit 1
              ask="stash list"; kept=$(at "$1" "$2") || exit 1
              files=""
              if [ -n "$2" ]; then ask="status --porcelain --ignore-submodules=none"; files=$(at "$1" "$2") || exit 1; fi
              echo "work $n $(printf '%s\n' "$files" | grep -c .)"
              echo "stashes $(printf '%s\n' "$kept" | grep -c .)"
            )
            # Submodules, checked out or not, of the clone and of its worktrees.
            found=$($limit find "$r/.git" -type d -name objects -prune -print)
            [ $? -lt 124 ] || echo unread
            printf '%s\n' "$found" | while IFS= read -r g; do
              g="${g%/objects}"
              [ -d "$g/refs" ] && [ "$g" != "$r/.git" ] || continue
              in_time || { echo unread; break; }
              holds "$g" "" || echo unread
            done
            { printf '%s\n' "$r"; printf '%s\n' "$list" | sed -n 's/^worktree //p'; } | while IFS= read -r top; do
              case "$top" in "$r"/*) continue ;; esac
              [ -d "$top" ] || continue
              if [ -n "${everything:-}" ]; then
                $limit find "$top" -name .git -prune -print
              else
                $limit find "$top" -mindepth 1 \( -name .git -o -type d \( \#(installed.map { "-name " + $0 }.joined(separator: " -o ")) \) \) -prune -print
              fi
              [ $? -lt 124 ] || echo unread
            done | sort -u | while IFS= read -r p; do
              case "$p" in unread) echo unread; continue ;; */.git) ;; *) echo skipped; continue ;; esac
              d="${p%/.git}"
              printf '%s\n' "$list" | grep -qxF "worktree $d" && continue
              # An empty folder of that name, as in test data.
              [ -d "$p" ] && [ ! -e "$p/HEAD" ] && [ ! -d "$p/objects" ] && continue
              in_time || { echo unread; break; }
              g=$(of "$d" rev-parse --absolute-git-dir) || { echo unread; continue; }
              case "$g" in "$r/.git"/*) continue ;; esac
              holds "$g" "$d" || echo unread
            done

            printf '%s\n' "$c" | grep -qx unread && exit 1
            for w in "$r"/.tako/worktrees/*/ "$r"/.claude/worktrees/*/; do
              [ -n "$(ls -A "$w")" ] || continue
              printf '%s\n' "$list" | grep -qxF "worktree ${w%/}" || exit 1
            done
          ) </dev/null 2>/dev/null || echo unread
        done
        """#

    init?(_ output: String) {
        var now: Int?
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            switch fields.first {
            case "now" where fields.count == 2: now = Self.number(fields[1])
            case "pane" where fields.count == 5:
                guard let activity = Self.number(fields[3]), let ticks = Self.number(fields[4]) else { continue }
                let pane = Pane(alive: fields[2] == "0", activity: activity, ticks: ticks)
                // A session with several panes runs while any does.
                if panes[fields[1]]?.alive != true { panes[fields[1]] = pane }
            case "mem": memory = BoxMemory(fields)
            case "listening" where fields.count == 1: listeners = listeners ?? []
            case "port" where fields.count == 3:
                guard let listener = BoxListener(owner: fields[1], address: fields[2]), (listeners?.count ?? .max) < Self.maxListeners else { continue }
                listeners?.append(listener)
            case "work" where fields.count == 3:
                guard let ahead = Self.number(fields[1]), let files = Self.number(fields[2]) else { continue }
                unpushed = (unpushed ?? 0) + ahead
                changed = (changed ?? 0) + files
            case "stashes" where fields.count == 2: stashes += Self.number(fields[1]) ?? 0
            case "unread" where fields.count == 1: isUnread = true
            case "skipped" where fields.count == 1: isPartial = true
            default: continue
            }
        }
        guard let now else { return nil }
        self.now = now
    }

    /// What the box holds that no remote has; nil from a poll that didn't look.
    func work(at date: Date) -> BoxWork? {
        guard isUnread || (unpushed != nil && changed != nil) else { return nil }
        return BoxWork(unpushed: unpushed ?? 0, changed: changed ?? 0, stashes: stashes, isUnread: isUnread, isPartial: isPartial ? true : nil, checkedAt: date)
    }

    /// Anything on the box can print these lines: a number no clock or count gets to is dropped,
    /// before a sum of such numbers could overflow and end Tako.
    private static func number(_ text: String) -> Int? {
        Int(text).flatMap { (0...1_000_000_000_000).contains($0) ? $0 : nil }
    }
}

/// Signs of life of one agent on a box, from one poll to the next. Hooks say what an agent means
/// to do; this says whether anything happens, which is what a paid box is judged by.
struct AgentPulse: Equatable {
    /// A tenth of a core over a whole poll: a build or a test run, not an idle prompt.
    static let busyTicksPerSecond = 10.0
    /// How old a poll may be to say anything about now.
    static let fresh: TimeInterval = 45
    /// An agent that says it works redraws its screen every second or so.
    static let stillAfter: TimeInterval = 120

    private var last: (now: Int, ticks: Int)?
    private(set) var seenAt: Date?
    private(set) var lastCPU: Date?
    private(set) var lastOutput: Date?

    static func == (a: AgentPulse, b: AgentPulse) -> Bool {
        a.last?.now == b.last?.now && a.last?.ticks == b.last?.ticks && a.seenAt == b.seenAt && a.lastCPU == b.lastCPU && a.lastOutput == b.lastOutput
    }

    mutating func note(_ pane: BoxSnapshot.Pane, boxNow: Int, at date: Date) {
        if let last, boxNow > last.now, Double(pane.ticks - last.ticks) / Double(boxNow - last.now) >= Self.busyTicksPerSecond { lastCPU = date }
        lastOutput = date.addingTimeInterval(-Double(max(0, boxNow - pane.activity)))
        last = (boxNow, pane.ticks)
        seenAt = date
    }

    func isBusy(at now: Date) -> Bool { lastCPU.map { now.timeIntervalSince($0) < Self.fresh } ?? false }

    /// Tako can see the box, and since `date` nothing has moved on it for two minutes.
    func isStill(since date: Date, at now: Date) -> Bool {
        guard let seenAt, now.timeIntervalSince(seenAt) < Self.fresh else { return false }
        let moved = [date, lastCPU, lastOutput].compactMap { $0 }.max() ?? date
        return now.timeIntervalSince(moved) >= Self.stillAfter
    }
}

extension BoxActivity {
    /// What one agent says about its box. An agent that isn't in a turn counts only by the CPU
    /// time it uses: its prompt may redraw all day.
    init(state: AgentState, lastHook: Date, stateChanged: Date, pulse: AgentPulse?, now: Date) {
        let inTurn = state == .working
        self.init(hasPanes: true, working: inTurn || pulse?.isBusy(at: now) == true,
                  lastSign: [lastHook, stateChanged, pulse?.lastCPU, inTurn ? pulse?.lastOutput : nil].compactMap { $0 }.max())
    }

    /// The project's agents together: one that works keeps the box for all.
    func merged(with other: BoxActivity) -> BoxActivity {
        BoxActivity(hasPanes: hasPanes || other.hasPanes, working: working || other.working,
                    lastSign: [lastSign, other.lastSign].compactMap { $0 }.max())
    }
}
