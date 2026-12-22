import Foundation

extension RiskyCommand {
    /// What each known program does that is the user's call: publishing, merging, deploying,
    /// deleting, or sending files away. Anything not named here passes.
    enum Rules {
        static let deletesData = "deleting data from a database", unreadSQL = "running SQL from a file nobody has read"

        static func reason(_ program: String, _ args: [String], command: ShellCommand, place: Place) -> String? {
            if asksForHelp(args) || (args.last == "--help" && explains(program)) { return nil }
            switch program {
            case "sudo", "doas": return "sudo"
            // The name it is run by afterwards says nothing.
            case "alias": return args.allSatisfy(isPlainAlias) ? nil : "an alias, which hides what it runs"
            case "git": return git(args, place: place)
            case "gh": return gh(args)
            case "curl", "wget": return transfer(program, args)
            case "scp", "sftp", "rsync": return copy(program, args)
            case "find", "fd": return find(args)
            case "vercel", "vc": return vercel(args)
            case "aws": return aws(args)
            case "docker", "podman", "docker-compose": return docker(program, args)
            case "ansible-playbook": return has(args, "--check", "--syntax-check", "--list-hosts", "--list-tasks") ? nil : "a deploy"
            case "railway" where has(args, "--set"): return "changing infrastructure"
            case "dropdb": return "dropping a table or database"
            case "rm", "unlink", "shred", "rimraf": return delete(program, args, place: place)
            case "tee", "cp", "mv", "ln", "install", "truncate": return startupFile(program, args) ?? (program == "truncate" ? databaseFile(args) : nil)
            case "sed", "perl": return args.contains(where: { $0.hasPrefix("-i") || $0.hasPrefix("-pi") }) ? startupFile(program, args) : nil
            case "chmod", "chown": return has(args, "--recursive") || hasShort(args, "R") ? "a recursive \(program)" : nil
            case "kill": return forces(args) ? "force-killing processes" : nil
            case "killall", "pkill": return "force-killing processes"
            case "security": return keychain(args)
            case "go", "swift", "cargo": return table(program, args) ?? builtTarget(program, args)
            case "crontab": return hasShort(args, "r") ? "deleting every scheduled job" : nil
            case "dd": return args.contains { $0.hasPrefix("of=/dev/") && $0 != "of=/dev/null" } ? "erasing a disk" : nil
            case "mongosh", "mongo": return args.contains(where: Code.deletesDocuments) ? deletesData : nil
            default: return runners.contains(program) ? table(program, args) ?? runner(program, args) : table(program, args) ?? secretStore(program, args)
            }
        }

        /// Programs with rules of their own.
        static let names = Set(subcommands.keys).union([
            "sudo", "doas", "git", "curl", "wget", "scp", "sftp", "rsync", "find", "vercel", "vc", "aws", "docker-compose", "ansible-playbook",
            "dropdb", "rm", "rimraf", "chmod", "chown", "kill", "killall", "pkill", "security",
        ]).union(runners)

        /// Asking for help or a version runs nothing. With anything else beside it, `--version 1.4.2` is
        /// what to deploy, and `--help` is up to the script.
        static func asksForHelp(_ args: [String]) -> Bool { [["--help"], ["-h"], ["--version"]].contains(args) }

        /// These print help for a subcommand instead of running it. `rm -rf src --help` deletes src.
        static func explains(_ program: String) -> Bool {
            !runners.contains(program) && (subcommands[program] != nil || ["git", "vercel", "vc", "docker-compose"].contains(program))
        }

        /// A rehearsal changes nothing.
        static func isRehearsal(_ args: [String]) -> Bool {
            args.indices.contains { at in
                if args[at] == "--dry-run" { return at + 1 == args.count || !["none", "false"].contains(args[at + 1]) }
                return args[at].hasPrefix("--dry-run=") && !["none", "false"].contains(args[at].dropFirst(10))
            }
        }

        // MARK: - Reading arguments

        static func has(_ args: [String], _ flags: String...) -> Bool {
            args.contains { arg in flags.contains { arg == $0 || arg.hasPrefix($0 + "=") } }
        }

        /// A single letter, alone or in a cluster: `-f` in `-fdx`.
        static func hasShort(_ args: [String], _ letters: String) -> Bool {
            args.contains { arg in arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().contains { letters.contains($0) } }
        }

        /// The arguments that aren't flags, without the values of flags known to take one.
        static func positional(_ args: [String], valueFlags: Set<String> = []) -> [String] {
            var result: [String] = [], skip = false
            for arg in args {
                if skip { skip = false; continue }
                if arg.hasPrefix("-"), arg != "-" { skip = valueFlags.contains(arg) } else { result.append(arg) }
            }
            return result
        }

        /// The arguments that aren't flags, for programs whose flags mostly take a value.
        static func withoutFlags(_ args: [String], values: Set<String>? = nil) -> [String] { positional(args, valueFlags: values ?? valueFlags) }

        private static func startupFile(_ program: String, _ args: [String]) -> String? {
            let files = positional(args)
            let written = ["cp", "ln", "install"].contains(program) ? Array(files.suffix(1)) : files
            return written.contains(where: RiskyRequest.isShellStartupFile) ? "a write to a shell startup file" : nil
        }

        // MARK: - Deleting

        /// Folders a tool makes again by itself. Not `build` or `out`: some projects keep their own files there.
        private static let rebuildable: Set<String> = [
            "node_modules", "dist", ".next", ".nuxt", ".output", ".svelte-kit", ".turbo", ".parcel-cache", ".vite", ".angular", ".expo",
            "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".venv", "coverage", ".nyc_output", "DerivedData", ".build",
            "target", ".gradle", ".dart_tool", "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "bun.lockb",
        ]

        private static func delete(_ program: String, _ args: [String], place: Place) -> String? {
            let files = args.filter { !$0.hasPrefix("-") }
            let isRecursive = program == "rimraf" || has(args, "--recursive") || hasShort(args, "rR")
            if isRecursive, files.isEmpty || !files.allSatisfy({ isRebuildable($0, place: place) }) { return "a recursive delete" }
            // A whole list, which can hold `-rf` too: `rm "${args[@]}"`.
            if args.contains(where: { $0.contains("[@]") || $0.contains("[*]") || $0 == "$@" || $0 == "$*" }) { return "a delete of files that can't be read" }
            return startupFile("rm", args) ?? databaseFile(files)
        }

        private static func isRebuildable(_ file: String, place: Place) -> Bool {
            // `{dist,../src}` names more than it seems to.
            guard !file.contains("{"), let parts = place.insideWorkspace(file) else { return false }
            return parts.contains(where: rebuildable.contains)
        }

        private static func databaseFile(_ files: [String]) -> String? { files.contains(where: isDatabaseFile) ? "deleting a database file" : nil }

        static func isDatabaseFile(_ path: String) -> Bool {
            let name = programName(path).lowercased(), words = name.split { !$0.isLetter && !$0.isNumber }
            guard !path.hasPrefix("/tmp/"), !path.hasPrefix("/private/tmp/"), Set(words).isDisjoint(with: ["test", "tests", "tmp", "temp"]) else { return false }
            return ["db", "db3", "sqlite", "sqlite3", "mdb", "rdb", "dump"].contains((name as NSString).pathExtension)
        }

        private static func forces(_ args: [String]) -> Bool {
            let signal = value(args, "-s", "--signal") ?? args.first.map { String($0.drop { $0 == "-" }) } ?? ""
            return ["9", "KILL", "SIGKILL"].contains(signal.uppercased()) && args.first?.hasPrefix("-") == true
        }

        // MARK: - git and GitHub

        /// Where git's subcommand is, past the flags before it and their values.
        static func gitAction(_ args: [String]) -> Int? {
            var index = 0
            while index < args.count, args[index].hasPrefix("-") {
                index += ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"].contains(args[index]) ? 2 : 1
            }
            return index < args.count ? index : nil
        }

        /// `git submodule foreach '…'`, `git rebase -x '…'` and `git bisect run …` run a command.
        static func commandsInGit(_ args: [String]) -> [String] {
            guard let at = gitAction(args) else { return [] }
            let rest = Array(args[(at + 1)...])
            switch (args[at], rest.first) {
            case ("submodule", "foreach"), ("bisect", "run"): return [rest.dropFirst().filter { $0 != "--recursive" }.joined(separator: " ")]
            case ("rebase", _): return rest.indices.dropLast().filter { ["-x", "--exec"].contains(rest[$0]) }.map { rest[$0 + 1] }
                + rest.filter { $0.hasPrefix("--exec=") }.map { String($0.dropFirst(7)) }
            // An alias is judged when it is made: nothing shows what it runs later.
            case ("config", _):
                guard let name = rest.firstIndex(where: { $0.lowercased().hasPrefix("alias.") }), name + 1 < rest.count else { return [] }
                return [rest[name + 1].hasPrefix("!") ? String(rest[name + 1].dropFirst()) : "git " + rest[name + 1]]
            default: return []
            }
        }

        private static func git(_ args: [String], place: Place) -> String? {
            guard let at = gitAction(args) else { return nil }
            // `git -c alias.x='push' x` hides what it does.
            if args[..<at].contains(where: { $0.hasPrefix("alias.") }) { return "a git command under another name" }
            let action = args[at], rest = Array(args[(at + 1)...]), names = positional(rest)
            let discards = "discarding uncommitted changes"
            switch action {
            case "push", "send-pack": return "a git push"
            case "lfs", "subtree": return names.first == "push" ? "a git push" : nil
            case "svn": return names.first == "dcommit" ? "a git push" : nil
            case "clean": return has(rest, "--dry-run") || hasShort(rest.map { String($0.prefix { $0 != "e" }) }, "n") ? nil : "git clean"
            case "rm": return !has(rest, "--cached") && (has(rest, "--force") || hasShort(rest, "f")) ? discards : nil
            case "credential": return Secrets.why
            case "reset": return has(rest, "--hard", "--merge", "--keep") ? "git reset --hard" : nil
            case "restore": return has(rest, "--staged") || hasShort(rest, "S") ? (has(rest, "--worktree") || hasShort(rest, "W") ? discards : nil) : discards
            case "checkout": return checkout(rest, place: value(Array(args[..<at]), "-C", "-C").map { moved(place, to: $0) } ?? place) ? discards : nil
            case "switch": return has(rest, "--discard-changes", "--force", "--force-create") || hasShort(rest, "fC") ? discards : nil
            case "stash": return ["drop", "clear"].contains(names.first ?? "") ? "deleting stashed changes" : nil
            case "branch": return has(rest, "--delete", "--force") || hasShort(rest, "dDf") ? "deleting or overwriting a branch" : nil
            case "tag": return has(rest, "--delete") || hasShort(rest, "d") ? "deleting a tag" : nil
            case "update-ref": return hasShort(rest, "d") ? "deleting a branch or tag" : nil
            case "worktree": return names.first == "remove" && (has(rest, "--force") || hasShort(rest, "f")) ? discards : nil
            case "reflog": return ["expire", "delete"].contains(names.first ?? "") ? "deleting git history" : nil
            case "gc", "prune": return action == "prune" || has(rest, "--prune") ? "deleting git history" : nil
            case "filter-branch", "filter-repo": return "rewriting git history"
            // An alias of the user's own: `git ship`.
            default: return action.contains("$") ? "a git command under another name" : ScriptName.reason(action)
            }
        }

        /// `env -C ..`, `pnpm --dir ../web`: where the wrapper runs its command.
        static func moved(_ place: Place, by args: [String]) -> Place {
            ["--chdir", "--dir", "--cwd", "--prefix"].lazy.compactMap { value(args, "-C", $0) }.first.map { moved(place, to: $0) } ?? place
        }

        private static func moved(_ place: Place, to folder: String) -> Place {
            var place = place
            place.follow(["cd", folder])
            return place
        }

        /// `git checkout` switches branches or throws away edits to files, by what it is given.
        private static func checkout(_ args: [String], place: Place) -> Bool {
            if has(args, "--force", "--ours", "--theirs") || hasShort(args, "fB") { return true }
            if has(args, "--track", "--orphan", "--detach") || hasShort(args, "bt") { return false }
            if let dashes = args.firstIndex(of: "--") { return dashes + 1 < args.count }
            let names = positional(args)
            guard let first = names.first, names.count == 1 else { return names.count > 1 }
            if first == "." || first.hasPrefix("./") || first.hasPrefix("../") || first.contains("*") { return true }
            var isFolder: ObjCBool = false
            guard let folder = place.folder, let path = place.path(first), FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return false }
            // When a branch has the same name, git switches to it or refuses. Without a repository to
            // ask, a folder is taken for a branch's namesake.
            return isBranch(first, in: folder).map { !$0 } ?? !isFolder.boolValue
        }

        /// Whether the repository around `folder` has a branch of that name, here or on a remote. Nil
        /// when there is no repository.
        private static func isBranch(_ name: String, in folder: String) -> Bool? {
            let files = FileManager.default
            var root = folder
            while !files.fileExists(atPath: root + "/.git") {
                guard root.count > 1 else { return nil }
                root = (root as NSString).deletingLastPathComponent
            }
            func resolve(_ path: String, from base: String) -> String { path.hasPrefix("/") ? path : base + "/" + path }
            func text(_ path: String) -> String? { (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) }
            var store = root + "/.git"
            // A worktree's .git is a file that points at the repository's.
            if let link = text(store), link.hasPrefix("gitdir: ") { store = resolve(String(link.dropFirst(8)), from: root) }
            if let common = text(store + "/commondir") { store = resolve(common, from: store) }
            if files.fileExists(atPath: store + "/refs/heads/" + name) { return true }
            let remotes = (try? files.contentsOfDirectory(atPath: store + "/refs/remotes")) ?? []
            if remotes.contains(where: { files.fileExists(atPath: store + "/refs/remotes/" + $0 + "/" + name) }) { return true }
            return text(store + "/packed-refs")?.split(separator: "\n").contains { line in
                guard let ref = line.split(separator: " ").last?.split(separator: "/", maxSplits: 3), ref.count > 2, ref[0] == "refs" else { return false }
                return ref[1] == "heads" ? ref[2...].joined(separator: "/") == name : ref[1] == "remotes" && ref.count == 4 && ref[3] == name
            } ?? false
        }

        private static func gh(_ args: [String]) -> String? {
            let words = withoutFlags(args)
            if words.starts(with: ["pr", "close"]), has(args, "--delete-branch") || hasShort(args, "d") { return "deleting or overwriting a branch" }
            if words.starts(with: ["repo", "create"]), has(args, "--push", "--public") { return "publishing a repository" }
            if words.starts(with: ["auth", "token"]) || has(args, "--show-token") { return Secrets.why }
            guard words.first == "api" else { return table("gh", args) }
            let method = value(args, "-X", "--method")?.uppercased()
            let sends = has(args, "--input", "--field", "--raw-field") || hasShort(args, "fF")
            // A query read from a file could be a mutation.
            if args.contains("graphql") { return has(args, "--input") || args.contains { $0.contains("mutation") || $0.contains("query=@") } ? "a change through the GitHub API" : nil }
            return (method ?? (sends ? "POST" : "GET")) == "GET" ? nil : "a change through the GitHub API"
        }

        /// The value of a flag written `-X PUT`, `-XPUT` or `--method=PUT`.
        static func value(_ args: [String], _ short: String, _ long: String) -> String? {
            for (index, arg) in args.enumerated() {
                if arg == short || arg == long { return index + 1 < args.count ? args[index + 1] : nil }
                if arg.hasPrefix(long + "=") { return String(arg.dropFirst(long.count + 1)) }
                if arg.hasPrefix(short), !arg.hasPrefix("--") { return String(arg.dropFirst(short.count)) }
            }
            return nil
        }

        // MARK: - Sending data

        private static func transfer(_ program: String, _ args: [String]) -> String? {
            let method = value(args, program == "curl" ? "-X" : "--method", program == "curl" ? "--request" : "--method")?.uppercased()
            let sends = program == "curl"
                ? has(args, "--upload-file", "--form", "--form-string", "--data", "--data-raw", "--data-binary", "--data-urlencode", "--json")
                    || hasShort(args.filter { !$0.hasPrefix("-X") }, "TFd")
                : has(args, "--post-data", "--post-file", "--body-data", "--body-file")
            let gets = has(args, "--get") || (program == "curl" && args.contains("-G"))
            guard (sends && !gets) || !["GET", "HEAD", "OPTIONS"].contains(method ?? "GET") else { return nil }
            // This machine's own dev server is part of ordinary testing.
            let targets = args.filter { $0.range(of: "^[a-zA-Z]+://", options: .regularExpression) != nil || isLocal($0) }
            return !targets.isEmpty && targets.allSatisfy(isLocal) ? nil : "sending data to another machine"
        }

        private static func isLocal(_ address: String) -> Bool {
            guard let found = address.range(of: #"^(https?://)?(localhost|[a-z0-9.-]+\.localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\])(:\d+)?([/?]|$)"#,
                                            options: [.regularExpression, .caseInsensitive]) else { return false }
            // A cloud box's port opened on this Mac: what is sent there leaves it.
            guard let port = address[found].range(of: #":\d+(?=[/?]?$)"#, options: .regularExpression) else { return true }
            return Int(address[port].dropFirst()).map { ForwardedPorts.entry($0) == nil } ?? false
        }

        private static func copy(_ program: String, _ args: [String]) -> String? {
            if program == "sftp" { return "an upload" }
            if program == "rsync", args.contains(where: { $0.hasPrefix("--del") }) { return "a recursive delete" }
            // `host:path` is another machine; a colon after a slash is part of a file's name.
            guard let destination = positional(args).last, let colon = destination.firstIndex(of: ":") else { return nil }
            return destination[..<colon].contains("/") ? nil : "an upload"
        }

        private static func find(_ args: [String]) -> String? {
            if args.contains("-delete") { return "a recursive delete" }
            return commandsInFind(args).contains { programName($0[0]) == "rm" } ? "a recursive delete" : nil
        }

        /// `ll='ls -la'`: a program that can only open the files it is given.
        private static func isPlainAlias(_ arg: String) -> Bool {
            guard let equals = arg.firstIndex(of: "=") else { return true }
            let body = arg[arg.index(after: equals)...], first = body.split(separator: " ").first.map(String.init) ?? ""
            return !body.contains { ";|&$`(\n".contains($0) } && ["ls", "cat", "bat", "grep", "rg", "head", "tail", "cd"].contains(first)
        }

        /// `-exec`, `-X`, and fd's short flags in one word, as in `-HIx`.
        private static func runsFiles(_ arg: String) -> Bool {
            if ["-exec", "-execdir", "-ok", "-okdir", "--exec", "--exec-batch"].contains(arg) { return true }
            guard arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.last == "x" || arg.last == "X" else { return false }
            return arg != "-regex" && arg != "-iregex" && arg.dropFirst().allSatisfy { $0.isLetter || $0.isNumber }
        }

        /// What `find -exec` and `fd -x` run on each file.
        static func commandsInFind(_ args: [String]) -> [[String]] {
            args.indices.filter { runsFiles(args[$0]) }
                .map { Array(args[($0 + 1)...].prefix { $0 != ";" && $0 != "+" }) }.filter { !$0.isEmpty }
        }

        // MARK: - Secrets, SQL files and containers

        /// The macOS keychain: everything but looking at its list and its certificates.
        private static func keychain(_ args: [String]) -> String? {
            let reads: Set = ["find-identity", "list-keychains", "default-keychain", "find-certificate", "verify-cert", "cms", "error", "help"]
            return positional(args).first.map(reads.contains) == false ? Secrets.why : nil
        }

        /// `kubectl get secret`, `fly secrets set`, `wrangler secret put`: a cloud tool's own store.
        private static func secretStore(_ program: String, _ args: [String]) -> String? {
            guard cloudTools.contains(program) else { return nil }
            let words = withoutFlags(args).map { $0.lowercased() }
            guard let at = words.firstIndex(where: { !$0.contains(" ") && $0.range(of: #"(^|[:/-])(secret|credential)s?([:/-]|$)"#, options: .regularExpression) != nil })
            else { return nil }
            let lists = words.count > at + 1 && ["list", "ls"].contains(words[at + 1]) || at > 0 && ["list", "ls"].contains(words[at - 1])
            return lists ? nil : Secrets.why
        }

        private static let cloudTools: Set<String> = [
            "kubectl", "oc", "k", "fly", "flyctl", "wrangler", "gcloud", "az", "supabase", "firebase", "eas", "heroku", "railway", "netlify", "ntl",
            "vault", "doppler", "infisical", "docker", "podman", "gh", "glab", "aws", "vercel", "doctl", "op", "sst", "convex",
        ]

        /// `psql -f drop.sql`: the file could hold anything.
        static func runsSQLFile(_ program: String, _ args: [String]) -> Bool {
            guard Programs.sqlClients.contains(program) else { return false }
            if ["psql", "pgcli", "usql", "cqlsh", "duckdb"].contains(program) {
                for (index, arg) in args.enumerated() where arg == "--file" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.hasSuffix("f")) {
                    if index + 1 < args.count, args[index + 1] != "-" { return true }
                }
            }
            return args.enumerated().contains { index, arg in
                guard arg.hasSuffix(".sql") || arg.hasSuffix(".sql.gz") else { return false }
                return !arg.hasPrefix("--out") && !(index > 0 && ["-o", "--output"].contains(args[index - 1]))
            }
        }

        private static func docker(_ program: String, _ args: [String]) -> String? {
            let words = withoutFlags(args), isCompose = program == "docker-compose" || words.first == "compose"
            let pushes = has(args, "--push") || args.contains { $0.contains("type=registry") }
            if pushes, !isRehearsal(args), !words.contains("run"), !words.contains("exec") { return "an upload" }
            if isCompose {
                guard let at = args.firstIndex(where: { ["down", "rm", "push"].contains($0) }), !words.contains("run"), !words.contains("exec") else { return nil }
                if args[at] == "push" { return "an upload" }
                return has(args, "--volumes") || hasShort(Array(args[at...]), "v") ? "deleting the data in a container's volumes" : nil
            }
            if words.starts(with: ["system", "prune"]), has(args, "--volumes") { return "deleting the data in a container's volumes" }
            if ["rm", "container"].contains(words.first ?? ""), words.contains("rm"), has(args, "--volumes") || hasShort(args, "v") {
                return "deleting the data in a container's volumes"
            }
            return table(program, args) ?? secretStore(program, args)
        }

        // MARK: - Deploys and infrastructure

        /// `vercel` alone, or with a folder, deploys.
        private static func vercel(_ args: [String]) -> String? {
            let words = positional(args, valueFlags: ["--cwd", "--scope", "-S", "--token", "-t", "-A", "-Q", "-e", "-b", "-m"])
            guard let action = words.first else { return "a deploy" }
            let changes: Set = ["deploy", "promote", "rollback", "redeploy", "remove", "rm", "alias", "rolling-release"]
            if changes.contains(action) || action == "." || action.contains("/") || has(args, "--prod") { return "a deploy" }
            return ["env", "domains", "dns", "certs", "project"].contains(action) && ["add", "rm", "remove", "update"].contains(words.dropFirst().first ?? "")
                ? "changing a deployed project" : nil
        }

        private static func aws(_ args: [String]) -> String? {
            let words = positional(args, valueFlags: ["--profile", "--region", "--output", "--endpoint-url", "--query"])
            guard words.count > 1 else { return nil }
            let service = words[0], action = words[1]
            if service == "s3" {
                if ["rm", "rb"].contains(action) || (action == "sync" && has(args, "--delete")) { return "deleting infrastructure" }
                return ["cp", "mv", "sync", "mb"].contains(action) && words.last?.hasPrefix("s3://") == true ? "an upload" : nil
            }
            if action == "deploy" { return "a deploy" }
            // These print keys.
            if action.contains("secret-value") || ["export-credentials", "get-session-token", "assume-role"].contains(action) { return Secrets.why }
            let changes = ["delete", "terminate", "remove", "put", "create", "update", "run", "start", "stop", "reboot", "modify",
                           "attach", "detach", "publish", "send", "invoke", "rotate", "tag", "untag", "deregister", "register", "revoke", "purge", "execute", "restore"]
            return changes.contains { action == $0 || action.hasPrefix($0 + "-") } ? "changing infrastructure" : nil
        }

        /// Subcommands by program: words in order, `|` between alternatives, `**` anywhere after.
        private static let subcommands: [String: [(path: String, why: String)]] = {
            let infrastructure = "changing infrastructure", deploy = "a deploy", publish = "publishing a package"
            var rules: [String: [(path: String, why: String)]] = [
                "gh": [("pr merge", "merging a pull request"), ("release create|edit|upload|delete|delete-asset", "a release"),
                       ("repo delete|archive|rename|edit", "deleting or changing a repository"), ("gist create|edit|delete", "an upload"),
                       ("workflow run", "running a GitHub workflow"), ("issue delete", "deleting an issue"),
                       ("variable|secret set|delete|remove", "changing a repository's settings")],
                "glab": [("mr merge|accept", "merging a pull request"), ("release create|upload|delete", "a release"),
                         ("repo|project delete|archive|transfer", "deleting or changing a repository"), ("snippet create", "an upload")],
                "railway": [("up|down|redeploy|delete|restart", deploy), ("service|environment|volume|project delete|remove", infrastructure),
                            ("variables|variable set|delete", infrastructure)],
                "netlify": [("sites:delete|env:set|env:unset|env:import", infrastructure)],
                "fly": [("launch|destroy|scale", deploy), ("apps|app|machine|machines|m|volumes|volume|vol|postgres|pg destroy|delete|remove", infrastructure)],
                "heroku": [("container:release|releases:rollback|rollback|pipelines:promote", deploy),
                           ("apps:destroy|pg:reset|pg:push|config:set|config:unset|ps:scale|addons:destroy", infrastructure)],
                "wrangler": [("publish|rollback|delete", deploy), ("versions|pages deploy|publish", deploy),
                             ("kv|r2|d1|queues ** delete|put", infrastructure)],
                "firebase": [("firestore:delete|functions:delete|hosting:disable|database:remove|database:set", infrastructure)],
                "eb": [("create|terminate", deploy)], "sam": [("delete|sync", infrastructure)],
                "serverless": [("remove", infrastructure)], "cdk": [("destroy", infrastructure)],
                "amplify": [("push|publish|delete", deploy)],
                "terraform": [("apply|destroy|import|taint|untaint", infrastructure), ("state rm|mv|push", infrastructure), ("workspace delete", infrastructure)],
                "terragrunt": [("apply|destroy|run-all", infrastructure)],
                "pulumi": [("up|update|destroy|refresh|cancel", infrastructure), ("stack rm", infrastructure)],
                "kubectl": [("apply|delete|create|replace|patch|scale|drain|cordon|uncordon|set|edit|label|annotate|autoscale|expose", infrastructure),
                            ("rollout restart|undo|pause|resume", infrastructure)],
                "helm": [("install|upgrade|uninstall|delete|rollback", infrastructure)],
                "helmfile": [("apply|sync|destroy|delete", infrastructure)],
                "gcloud": [("** delete|create|update|set-iam-policy|add-iam-policy-binding|reset|resize|patch", infrastructure),
                           ("storage cp|mv|rm|rsync", "an upload"), ("builds submit", "an upload")],
                "az": [("** config-zip", deploy), ("** delete|create|update|purge|up", infrastructure), ("storage ** upload|upload-batch", "an upload")],
                "doctl": [("** delete|create|update|rm", infrastructure)],
                "supabase": [("db push|reset", infrastructure), ("migration repair", infrastructure), ("projects delete", infrastructure)],
                "prisma": [("migrate reset", deletesData), ("db push", "changing a database")],
                "drizzle-kit": [("push|drop", "changing a database")],
                "rails": [("db:drop|db:reset|db:purge|db:truncate_all|db:drop:all|db:migrate:reset|db:schema:load", deletesData)],
                "manage.py": [("flush|reset_db|reset_schema", deletesData), ("migrate ** zero", deletesData)],
                "artisan": [("migrate:fresh|migrate:refresh|migrate:reset|migrate:rollback|db:wipe", deletesData)],
                "setup.py": [("** upload|register", publish)],
                "redis-cli": [("** flushall|flushdb", deletesData)],
                "mysqladmin": [("** drop", deletesData)], "alembic": [("downgrade", "changing a database")],
                "pg_restore": [("", "overwriting a database")], "mongorestore": [("", "overwriting a database")],
                "docker": [("push", "an upload"), ("image|manifest|plugin push", "an upload"), ("volume rm|remove|prune", "deleting the data in a container's volumes"),
                           ("stack deploy|up", deploy), ("stack|service rm|remove|update|scale|rollback", infrastructure)],
                "npm": [("publish|unpublish|deprecate", publish), ("dist-tag add|rm", publish)],
                "cargo": [("publish|yank", publish), ("release", "a release")], "gem": [("push|yank", publish)], "twine": [("upload", publish)],
                "poetry": [("publish", publish)], "uv": [("publish", publish)], "hatch": [("publish", publish)],
                "pod": [("trunk push", publish)], "changeset": [("publish", publish)], "lerna": [("publish", publish)],
                "goreleaser": [("release", "a release")], "semantic-release": [("", "a release")], "release-it": [("", "a release")],
                "eas": [("submit|update", "a release")], "expo": [("publish", "a release")],
                "altool": [("", "an upload")], "notarytool": [("submit", "an upload")], "xcrun": [("altool", "an upload"), ("notarytool submit", "an upload")],
                "gsutil": [("cp|mv|rm|rsync|rb", "an upload")], "rclone": [("copy|copyto|sync|move|moveto|delete|purge|rcat", "an upload")],
                "hf": [("upload|upload-large-folder", "an upload"), ("repo delete", "deleting or changing a repository")],
                "make": [("apply|destroy", "changing infrastructure")],
                "fastlane": [("** beta|alpha|production|internal|pilot|deliver|supply|testflight", "a release")],
                "dotnet": [("nuget push|delete", publish)],
                "jj": [("git push", "a git push")], "hg": [("push", "a git push")], "gt": [("submit|ss|merge", "a git push")],
                "diskutil": [("erasedisk|erasevolume|partitiondisk|zerodisk|secureerase", "erasing a disk")], "mkfs": [("", "erasing a disk")],
                "op": [("read|inject", Secrets.why), ("item|document get", Secrets.why)], "pass": [("show", Secrets.why)],
                "vault": [("read|write|delete", Secrets.why), ("kv get|put|delete|patch|destroy", Secrets.why)],
                "gh-pages": [("", deploy)],
            ]
            let aliases = ["ntl": "netlify", "flyctl": "fly", "sls": "serverless", "tofu": "terraform", "oc": "kubectl", "k": "kubectl",
                           "rake": "rails", "pnpm": "npm", "yarn": "npm", "bun": "npm", "podman": "docker", "huggingface-cli": "hf",
                           "gmake": "make", "just": "make", "django-admin": "manage.py", "django": "manage.py"]
            for (alias, program) in aliases { rules[alias] = rules[program] }
            for manager in ["npm", "pnpm", "yarn", "bun"] {
                rules[manager]?.append(("npm publish", publish))
            }
            return rules
        }()

        private static let valueFlags: Set<String> = [
            "-R", "--repo", "-n", "--namespace", "--context", "--cluster", "--kubeconfig", "-f", "--filename", "--project", "--region",
            "--zone", "-C", "--prefix", "--cwd", "--dir", "-w", "--workspace", "--filter", "--access", "--tag", "--registry",
            "--name", "--network", "--entrypoint", "-s", "--service", "-e", "--environment", "-a", "--app", "-c", "--config", "--profile", "--stack", "-u", "-h", "-p", "-H",
        ]

        private static func table(_ program: String, _ args: [String]) -> String? {
            guard let rules = subcommands[program] else { return nil }
            if isRehearsal(args) { return nil }
            // The same letter takes a value in one program and not in another, so both readings count.
            let readings = [positional(args, valueFlags: valueFlags), positional(args)].map { $0.map { $0.lowercased() } }
            return rules.first { rule in
                readings.contains { matches($0[...], rule.path.split(separator: " ")[...]) }
            }?.why
        }

        private static func matches(_ words: ArraySlice<String>, _ path: ArraySlice<Substring>) -> Bool {
            guard let step = path.first else { return true }
            if step == "**" { return words.indices.contains { matches(words[$0...], path.dropFirst()) } }
            guard let word = words.first, step.split(separator: "|").contains(Substring(word)) else { return false }
            return matches(words.dropFirst(), path.dropFirst())
        }

        /// `go run ./cmd/deploy`, `swift run release`, `cargo run --bin deploy`, `cargo xtask release`.
        private static func builtTarget(_ program: String, _ args: [String]) -> String? {
            let words = positional(args, valueFlags: ["--package-path", "-p", "--package", "--manifest-path", "--features", "-c"])
            if program == "swift", words.first == "package" { return ScriptName.reason(ofSubcommands: Array(words.dropFirst())) }
            guard let action = words.first, ["run", "xtask", "make"].contains(action), !isRehearsal(args) else { return nil }
            let target = program == "cargo" && action == "run" ? value(args, "--bin", "--bin") : words.dropFirst().first
            return target.flatMap(ScriptName.reason(ofFile:))
        }

        // MARK: - Task runners

        /// Their arguments are the names of tasks a project wrote itself.
        static let runners: Set<String> = [
            "make", "gmake", "just", "task", "mage", "rake", "invoke", "inv", "fab", "poe", "nox", "tox", "grunt", "gulp", "ant", "mvn", "mvnw", "gradle",
            "gradlew", "sbt", "lein", "mix", "composer", "fastlane", "cap", "kamal", "turbo", "nx", "lerna", "moon", "bazel", "npm-run-all",
            "npm-run-all2", "run-s", "run-p", "rushx",
        ]

        /// `make -n`, `make -kn`, but not `make -Cinfra`: after such a letter comes its value.
        static func onlyPrints(_ args: [String]) -> Bool {
            args.contains { arg in
                arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().prefix { !"CdfIjloWE".contains($0) }.contains("n")
            }
        }

        static func runner(_ program: String, _ args: [String]) -> String? {
            // `make -n deploy` prints what it would do.
            let makes = ["make", "gmake", "just"].contains(program)
            if isRehearsal(args), makes || ["turbo", "nx", "rake", "gradle", "gradlew"].contains(program) { return nil }
            if makes, has(args, "--just-print") || onlyPrints(args) { return nil }
            var words = withoutFlags(args).filter { !isAssignment($0) }
            if program == "bazel", words.first != "run" { return nil }
            if program == "composer", ["require", "remove", "update", "install"].contains(words.first ?? "") { return nil }
            // The task is after the project: `nx run web:deploy`, `nx deploy web`.
            if program == "nx" {
                let tasks = [value(args, "-t", "--target"), value(args, "-t", "--targets")].compactMap { $0 }
                words = tasks + (words.first == "run" ? words.dropFirst().prefix(1).map { String($0.drop { $0 != ":" }) } : Array(words.prefix(1).filter { $0 != "reset" }))
            }
            // `:app:bundleRelease`
            if program.hasPrefix("gradle") { words = words.map { programName($0.replacingOccurrences(of: ":", with: "/")) } }
            return words.firstReason { ScriptName.reason($0) }
        }
    }
}

// MARK: - Names of scripts

extension RiskyCommand {
    /// What the name of a script, task or subcommand says it does: `release:prod`, `db-reset`,
    /// `scripts/deploy.sh`, `publishToSonatype`.
    enum ScriptName {
        private static let releases: [String: String] = [
            "deploy": "a deploy", "redeploy": "a deploy", "undeploy": "a deploy", "promote": "a deploy", "rollback": "a deploy", "publish": "publishing a package",
            "release": "a release", "ship": "a release", "testflight": "a release", "submit": "a release", "push": "a push", "upload": "an upload",
        ]
        /// `test:deploy` and `get-latest-release` only look, unless it goes on: `test-and-deploy`.
        private static let looks: Set<String> = [
            "test", "tests", "lint", "check", "verify", "validate", "typecheck", "format", "fmt", "mock", "get", "fetch", "download", "list", "show", "view", "find", "print",
        ]
        /// With these first, "release" is a kind of build.
        private static let builds: Set<String> = ["build", "bundle", "compile", "assemble", "package", "start", "dev", "watch", "clean", "install", "archive", "profile"]
        /// `release:notes`, `deploy:dry-run`.
        private static let harmless: Set<String> = ["notes", "changelog", "dry", "dryrun", "check", "status", "log", "logs", "list", "plan", "help", "notification", "notifications"]

        private static let data: Set<String> = [
            "db", "database", "databases", "data", "schema", "table", "tables", "postgres", "postgresql", "pg", "mysql", "mariadb", "mongo", "mongodb",
            "redis", "sqlite", "sql", "prisma", "supabase", "ecto", "volume", "volumes", "migrate", "migration", "migrations",
        ]
        private static let wipes: Set<String> = [
            "reset", "drop", "wipe", "nuke", "destroy", "truncate", "flush", "purge", "erase", "delete", "clear", "clean", "fresh", "refresh", "recreate",
            "teardown", "restore", "remove", "rm", "rollback",
        ]
        private static let wipesAlone: Set<String> = ["reset", "drop", "wipe", "nuke", "destroy", "teardown"]
        private static let rebuilt: Set<String> = ["cache", "caches", "dist", "modules", "deps", "test", "tests", "snapshots"]

        static func reason(_ name: String) -> String? {
            if name.contains("$") { return "a script whose name can't be read" }
            let words = split(name)
            if let why = dataReason(words) { return why }
            let isSafe = !rebuilt.isDisjoint(with: words)
            if !isSafe, words.count == 1 ? wipesAlone.contains(words[0]) : !Set(["destroy", "nuke", "wipe"]).isDisjoint(with: words) {
                return "a script that deletes or resets something"
            }
            return releaseReason(words)
        }

        static func isTest(_ file: String) -> Bool { file.contains(".test.") || file.contains(".spec.") || file.hasPrefix("test_") || file.contains("_test.") }

        /// `test:deploy`, `build:release`: a name that says it only looks or builds.
        static func isOrdinaryKind(_ name: String) -> Bool {
            let words = split(name)
            return words.first.map { looks.contains($0) || builds.contains($0) } == true && reason(name) == nil
        }

        /// The file's name without its extension, or its folder's when the name says nothing: `deploy/run.sh`.
        static func reason(ofFile path: String) -> String? {
            let name = programName(path)
            if isTest(name) { return nil }
            var base = (name as NSString).deletingPathExtension
            if ["run", "main", "index", "start", "all", "cli", "__main__"].contains(base) {
                base = programName((path as NSString).deletingLastPathComponent)
            }
            // A path built from a variable says as much as the part that can be read.
            return reason(base.replacingOccurrences(of: "$", with: " "))
        }

        /// The first words given to a program nothing knows. Only "deploy" and "publish" count further on.
        static func reason(ofSubcommands words: [String]) -> String? {
            let words = words.filter { !$0.contains(where: \.isWhitespace) && !$0.contains("://") && !$0.contains("$") }
            for (index, word) in words.enumerated() {
                if isPath(word) { if let why = reason(ofFile: word) { return why }; continue }
                guard !word.contains("/"), !word.contains("."), let why = releaseReason(split(word)) else { continue }
                if index < 2 || why == releases["deploy"] || why == releases["publish"] { return why }
            }
            return dataReason(words.prefix(3).filter { !$0.contains("/") }.flatMap(split))
        }

        /// A script to run, not a folder or a document.
        static func isPath(_ word: String) -> Bool {
            let file = (word as NSString).pathExtension
            if ["sh", "bash", "zsh", "fish", "command", "py", "js", "mjs", "cjs", "ts", "mts", "cts", "rb", "pl", "php", "lua", "sol"].contains(file) { return true }
            return file.isEmpty && !word.hasSuffix("/") && ["./", "../", "/", "~/"].contains { word.hasPrefix($0) }
        }

        private static func split(_ name: String) -> [String] {
            name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
                .lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }

        private static func dataReason(_ words: [String]) -> String? {
            let all = Set(words)
            guard !all.isDisjoint(with: data), all.isDisjoint(with: rebuilt) else { return nil }
            if !all.isDisjoint(with: wipes) { return Rules.deletesData }
            let migratesLive = !all.isDisjoint(with: ["migrate", "migration", "migrations"]) && !all.isDisjoint(with: ["prod", "production", "live"])
            return migratesLive || all.contains("push") ? "changing a database" : nil
        }

        private static func releaseReason(_ words: [String]) -> String? {
            guard let first = words.first, Set(words).isDisjoint(with: harmless) else { return nil }
            let goesOn = words.contains("and") || words.contains("then")
            if !goesOn, looks.contains(first) { return nil }
            return words.firstReason { word in
                if word == "release", builds.contains(first), !goesOn { return nil }
                if word == "publish", words.contains("local") { return nil }
                return releases[word]
            }
        }
    }
}

// MARK: - Secrets

extension RiskyCommand {
    /// A pattern read once, for checks made on every word.
    struct Pattern {
        private let regex: NSRegularExpression?
        init(_ pattern: String) { regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }
        func matches(_ text: String) -> Bool { regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    }

    enum Secrets {
        static let why = "secrets or credentials"

        private static let readers: Set<String> = ["cat", "bat", "head", "tail", "less", "more", "cp", "mv", "rm", "source", ".", "open", "base64", "strings", "pbcopy", "jq", "yq"]
        /// Their values are text for people.
        private static let textFlags: Set<String> = ["--message", "--title", "--body", "--notes", "--subject", "--search", "--grep", "--description", "-t", "-b", "-S", "-n"]

        static func reason(_ program: String, _ args: [String], source: ShellCommand?) -> String? {
            // `echo $CLIENT_SECRET` prints it, whichever program the word is given to.
            if args.contains(where: { isExpanded(in: $0) }) { return why }
            if program == "printenv", args.contains(where: isNamed) { return why }
            if Programs.searches.contains(program), prints(source), args.contains(where: isNamed) { return why }
            if Programs.namesOnly.contains(program) || ["echo", "printf", "export"].contains(program) { return nil }
            return files(program, args).contains { isFile($0, isPath: readers.contains(program)) } ? why : nil
        }

        static func isExpanded(in text: String) -> Bool {
            text.contains("$") && expanded.matches(text)
        }

        /// `env | grep SECRET`
        private static func prints(_ source: ShellCommand?) -> Bool {
            guard let words = source.map({ withoutPrefixes($0.words) }), let first = words.first else { return false }
            return words.count == 1 && ["env", "printenv", "set", "export"].contains(first)
        }

        private static func isNamed(_ word: String) -> Bool { named.matches(word) }

        /// The words that could be files the program opens.
        private static func files(_ program: String, _ args: [String]) -> [String] {
            var args = args
            if program == "git" || program == "gh" || program == "glab" { args = withoutText(program, args) }
            if program == "git", args.first(where: { !$0.hasPrefix("-") }).map(opensFiles) == false { return [] }
            if program == "git", let grep = args.firstIndex(of: "grep"), let pattern = args[(grep + 1)...].firstIndex(where: { !$0.hasPrefix("-") }) { args.remove(at: pattern) }
            if Programs.searches.contains(program), !args.contains("-e"), let pattern = args.firstIndex(where: { !$0.hasPrefix("-") }) { args.remove(at: pattern) }
            var previous = ""
            return args.filter { arg in
                defer { previous = arg }
                let excludes = ["--exclude", "--ignore"]
                return !arg.hasPrefix("!") && !excludes.contains(previous) && !excludes.contains { arg.hasPrefix($0) } && !arg.contains("=!")
            }
        }

        private static func opensFiles(_ action: String) -> Bool {
            ["add", "show", "diff", "commit", "rm", "mv", "checkout", "restore", "cat-file", "blame", "stage", "log", "grep"].contains(action)
        }

        private static func withoutText(_ program: String, _ args: [String]) -> [String] {
            let texts = textValues(program, args)
            return args.indices.filter { index in
                let isSetting = program == "git" && (["-C", "-c"].contains(args[index]) || (index > 0 && ["-C", "-c"].contains(args[index - 1])))
                return !texts.contains(index) && !isSetting
            }.map { args[$0] }
        }

        /// Where the messages, titles and searches are: `-m "…"`, `--title=…`.
        static func textValues(_ program: String, _ args: [String]) -> Set<Int> {
            var texts: Set<Int> = [], skip = false
            for (index, arg) in args.enumerated() {
                if skip { skip = false; texts.insert(index); continue }
                // `git commit -am "…"`
                skip = arg.hasPrefix("--") || program != "git" ? textFlags.contains(arg) : arg.hasPrefix("-") && arg.hasSuffix("m")
                if textFlags.contains(where: { arg.hasPrefix($0 + "=") }) { texts.insert(index) }
            }
            return texts
        }

        /// A file that holds secrets, by its name. `isPath` when the word is known to be a file.
        static func isFile(_ word: String, isPath: Bool = false) -> Bool {
            guard !word.contains("://"), isPath || !word.contains(where: \.isWhitespace) || word.hasPrefix("/") || word.hasPrefix("~") else { return false }
            if known.matches(word) { return true }
            // `KEY=secrets.json`, `HEAD:config/secrets.yml`, `@credentials.json`
            return word.split(whereSeparator: { "=:@,".contains($0) }).contains { isNamedFile(String($0), isPath: isPath) }
        }

        private static let known = Pattern(#"(^|[^a-z0-9_])\.env(?!\.(example|sample|template|dist|defaults?)\b)\b|\.ssh/|\.aws/|\.gnupg/|\.kube/config|/keychains/|\.netrc\b|\bid_(rsa|ed25519)\b"#)
        private static let named = Pattern("secret|credential"), expanded = Pattern(#"\$\{?\w*(secret|credential)"#)

        private static let readable: Set<String> = [
            "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "swift", "go", "rs", "java", "kt", "rb", "php", "c", "h", "cpp", "hpp", "m", "mm", "cs", "vue", "svelte",
            "sh", "sql", "sol", "tf", "proto", "graphql", "snap", "md", "mdx", "rst", "html", "css", "scss", "png", "jpg", "svg", "log",
        ]

        /// Code and documents about secrets aren't secrets: `src/secret.ts`, `docs/credentials.md`.
        private static func isNamedFile(_ path: String, isPath: Bool) -> Bool {
            let parts = path.lowercased().split(separator: "/").map(String.init)
            guard let name = parts.last else { return false }
            let kind = (name as NSString).pathExtension
            if kind == "env", name != "process.env", !name.hasSuffix("meta.env"), !name.contains("(") { return true }
            let stores: Set = ["secret", "secrets", ".secrets", "credentials", ".credentials"]
            if stores.contains(kind) { return true }
            guard !readable.contains(kind), isPath || path.contains("/") || !kind.isEmpty else { return false }
            if kind.isEmpty { return (isPath ? isNamed(name) : stores.contains(name)) || (parts.dropLast().contains { [".secrets", "secrets"].contains($0) } && isPath) }
            return isNamed(name) || !stores.isDisjoint(with: parts.dropLast())
        }
    }
}

// MARK: - Code given on the line

extension RiskyCommand {
    /// Python, JavaScript and the like: nothing here parses them, so only words give them away.
    enum Code {
        private static let deletes = Pattern(#"\brmtree\b|\brm(Sync)?\([^;\n]{0,100}recursive|\brimraf\b"#)
        private static let documents = Pattern(#"\bdropDatabase\b|\.drop\(|\bdelete(Many|One)\(|\.(delete|destroy)_all\b"#)
        private static let environment = Pattern(#"(environ|getenv|\benv)\W{1,3}\w*(secret|credential)"#)
        private static let deploys = Pattern(#"\bdeploy\w*\("#)
        private static let quoted = try? NSRegularExpression(pattern: #""([^"\n]+)"|'([^'\n]+)'|`([^`]+)`"#)
        private static let launches = Pattern(#"system|subprocess|popen|exec|spawn|child_process|shell script|\$`"#)

        static func reason(_ text: String) -> String? {
            // Words like "deploy" and "secret" are in too much ordinary code to count alone.
            if let why = RiskyRequest.textReason(text), why != "a deploy", why != Secrets.why { return why }
            if deletes.matches(text) { return "a recursive delete" }
            if deletesDocuments(text) { return Rules.deletesData }
            if deploys.matches(text) { return "a deploy" }
            let opens = strings(in: text).contains { Secrets.isFile($0) }
            return opens || environment.matches(text) ? Secrets.why : nil
        }

        static func deletesDocuments(_ text: String) -> Bool { documents.matches(text) }

        /// The strings it could be handing to a shell, when it starts other programs at all.
        static func commands(in text: String) -> [String] {
            guard launches.matches(text) else { return [] }
            // `["gh", "pr", "merge"]`
            return strings(in: text.replacingOccurrences(of: #"["']\s*,\s*\[?\s*["']"#, with: " ", options: .regularExpression))
        }

        private static func strings(in text: String) -> [String] {
            guard let quoted else { return [] }
            var seen: Set<String> = []
            return quoted.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                (1...3).lazy.compactMap { Range(match.range(at: $0), in: text) }.first.map { String(text[$0]) }
            }.filter { seen.insert($0).inserted }
        }
    }
}

// MARK: - Kinds of programs

extension RiskyCommand {
    enum Programs {
        /// The program a word names: `npx vercel@latest` runs vercel, `python3.12` python, and a Mac's
        /// disk doesn't tell RM from rm.
        static func name(of word: String) -> String {
            let name = programName(word).split(separator: "@").first.map(String.init) ?? ""
            if name.hasPrefix("python"), name.dropFirst(6).allSatisfy({ $0.isNumber || $0 == "." }) { return "python" }
            let lower = name.lowercased()
            return !isKnown(name) && isKnown(lower) ? lower : name
        }

        /// They only name a file: nothing in it is read.
        static let namesOnly: Set<String> = ["ls", "stat", "test", "[", "[[", "touch", "basename", "dirname", "realpath", "du", "wc", "mkdir", "cd", "which"]
        static let searches: Set<String> = ["grep", "egrep", "fgrep", "rg", "ag", "ack"]
        /// Wrappers whose first plain word is the program.
        static let plainWrappers: Set<String> = [
            "npx", "pnpx", "bunx", "uvx", "time", "nohup", "command", "xargs", "nice", "caffeinate", "stdbuf", "env", "timeout", "gtimeout", "corepack", "ht",
        ]
        /// Programs that open, build or test the files they are given, and do nothing else with a name.
        static let fileTools: Set<String> = ordinary.subtracting(Rules.runners).subtracting(wrappers).subtracting([
            "swift", "cargo", "go", "docker", "podman", "docker-compose", "kubectl", "oc", "k", "helm", "helmfile", "aws", "vercel", "vc", "security", "git", "gh",
            "glab", "xcrun", "dotnet", "tako", "xcodebuild", "cmake", "ninja", "java", "find", "fd", "curl", "wget", "rm", "echo", "printf", "vim", "vi",
            "open", "brew", "dotnet", "for", "case", "select", "in", "export", "read", "set", "local", "declare", "typeset", "readonly", "return", "kill", "history", "done", "fi", "esac",
        ])

        static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
        static let interpreters: Set<String> = [
            "python", "pypy", "node", "nodejs", "tsx", "ts-node", "deno", "ruby", "perl", "php", "osascript", "lua", "Rscript",
        ]
        static let packageManagers: Set<String> = ["npm", "pnpm", "yarn", "bun"]
        static let containers: Set<String> = ["docker", "podman", "docker-compose", "devcontainer", "kubectl", "oc", "k"]
        static let wrappers: Set<String> = containers.union(needsRun).union([
            "env", "command", "builtin", "exec", "nohup", "nice", "time", "timeout", "gtimeout", "stdbuf", "caffeinate", "setsid",
            "xargs", "parallel", "watch", "entr", "ht", "npx", "pnpx", "bunx", "uvx", "dotenv", "cross-env", "corepack", "ssh",
        ])
        /// They run something only after `run` or `exec`; `uv add`, `poetry install` don't.
        static let needsRun: Set<String> = ["uv", "poetry", "bundle", "mise", "asdf", "direnv", "doppler", "op", "infisical", "pipx", "nvm", "fnm", "railway", "heroku", "pdm", "hatch",
                                             "conda", "mamba", "micromamba", "rbenv", "pyenv", "nodenv", "goenv", "jenv", "rustup", "rvm", "volta", "pixi"]
        /// Words of the wrapper's own before the command.
        static let wrapperWords: Set<String> = ["run", "exec", "x", "tool", "compose", "heavy", ".", "{}"]

        static let sqlClients: Set<String> = [
            "psql", "mysql", "mariadb", "sqlite3", "sqlcmd", "duckdb", "clickhouse-client", "clickhouse", "bq", "snowsql", "cockroach", "turso",
            "wrangler", "supabase", "prisma", "rails", "heroku", "pgcli", "mycli", "usql", "cqlsh", "neonctl", "pscale",
        ]

        /// Their arguments are package names, not commands.
        static let packageCommands: Set<String> = [
            "install", "i", "ci", "add", "remove", "rm", "uninstall", "un", "update", "up", "upgrade", "info", "view", "show", "why",
            "ls", "list", "outdated", "link", "unlink", "config", "audit", "pack", "search", "create", "init", "import", "dedupe", "prune", "store", "cache", "patch",
        ]

        /// Flags before a script's name that take a value. pnpm's `-w` doesn't, npm's does.
        static func packageFlags(_ program: String) -> Set<String> {
            let common: Set = ["--filter", "-F", "-C", "--prefix", "--cwd", "--dir", "--workspace", "--access", "--tag", "--registry", "--otp", "--include", "--from"]
            return program == "npm" ? common.union(["-w"]) : common
        }

        static let interpreterValueFlags: Set<String> = ["-W", "-X", "-r", "--require", "--import", "--loader", "--env-file", "-C", "--conditions", "-I", "--tsconfig", "-d", "-l"]

        /// The flag before code written on the line: `-c`, `-e`, `-pe`, `-r`.
        static func givesCode(_ program: String, _ flag: String) -> Bool {
            switch program {
            case "python", "pypy": return !flag.hasPrefix("--") && flag.hasSuffix("c")
            case "node", "nodejs", "tsx", "ts-node": return ["-e", "--eval", "-p", "--print", "-pe"].contains(flag)
            case "php": return flag == "-r"
            default: return !flag.hasPrefix("--") && (flag.hasSuffix("e") || flag.hasSuffix("E"))
            }
        }

        static func isKnown(_ program: String) -> Bool {
            Rules.names.contains(program) || shells.contains(program) || interpreters.contains(program) || packageManagers.contains(program)
                || wrappers.contains(program) || sqlClients.contains(program) || ordinary.contains(program) || program.hasPrefix("python3")
        }

        /// What they are given is a file, a pattern, a name or text, never a command to run. The
        /// rules above still apply to the ones that have any.
        static let ordinary: Set<String> = Set("""
        echo printf true false : test [ [[ ls stat basename dirname mkdir rmdir cd pushd popd pwd which whereis type man sleep wait exit return set unset local \
        declare typeset readonly export read shift for case select esac done fi in seq date uname hostname id whoami touch du df realpath readlink say open code \
        cursor vim vi nano emacs tree file hash ulimit umask jobs fg bg disown history kill ps lsof pgrep top printenv \
        cat bat head tail less more grep egrep fgrep rg ag ack sed awk gawk cut sort uniq wc tr jq yq diff cmp comm paste column fold nl tee cp mv ln rm install \
        chmod chown tar zip unzip gzip gunzip base64 md5 md5sum shasum sha256sum xxd od strings hexdump split shuf rev cksum pbcopy pbpaste fzf delta find fd rsync \
        scp curl wget git gh glab docker podman docker-compose kubectl oc k helm helmfile aws vercel vc security openssl
        """.split(separator: " ").map(String.init)).union(devTools).union(Rules.runners)

        /// They build, test or check code; a bare word is the name of a test or a target.
        static let devTools: Set<String> = Set("""
        eslint prettier tsc vitest jest mocha ava playwright cypress pytest mypy ruff black isort flake8 pylint pyright shellcheck shfmt swift swiftc swiftlint \
        swiftformat xcodebuild xcodegen xcrun codesign simctl clang gcc g++ cc cmake ninja meson cargo rustc rustup rustfmt go gofmt golangci-lint java javac kotlinc \
        dotnet brew pip pip3 apt apt-get conda nvm fnm corepack rbenv lsb_release vite webpack rollup esbuild storybook tailwindcss postcss biome \
        oxlint knip markdownlint actionlint hadolint yamllint gitleaks rspec rubocop phpunit phpstan ktlint detekt ffmpeg convert magick tako
        """.split(separator: " ").map(String.init))
    }
}

extension Sequence {
    /// The first reason any of them gives. Each is asked once, unlike with `lazy.compactMap`.
    func firstReason(_ judge: (Element) -> String?) -> String? {
        for element in self { if let why = judge(element) { return why } }
        return nil
    }
}
