import Foundation

extension RiskyCommand {
    /// What each known program does that is the user's call: publishing, merging, deploying,
    /// deleting, or sending files away. Anything not named here passes.
    enum Rules {
        static func reason(_ program: String, _ args: [String], command: ShellCommand, workspace: String?) -> String? {
            // Asking for help or a version runs nothing.
            if args.contains("--help") || args == ["-h"] || args.contains("--version") { return nil }
            switch program {
            case "git": return git(args, workspace: workspace)
            case "gh": return gh(args)
            case "curl", "wget": return transfer(program, args)
            case "scp", "sftp", "rsync": return copy(program, args)
            case "find": return find(args)
            case "vercel", "vc": return vercel(args)
            case "aws": return aws(args)
            case "ansible-playbook": return has(args, "--check", "--syntax-check", "--list-hosts", "--list-tasks") ? nil : "a deploy"
            case "railway" where has(args, "--set"): return "changing infrastructure"
            case "dropdb": return "dropping a table or database"
            case "tee", "cp", "mv", "ln", "install", "rm", "truncate": return startupFile(program, args)
            case "sed", "perl": return args.contains(where: { $0.hasPrefix("-i") }) ? startupFile(program, args) : nil
            default: return table(program, args)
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

        private static func startupFile(_ program: String, _ args: [String]) -> String? {
            let files = positional(args)
            let written = ["cp", "ln", "install"].contains(program) ? Array(files.suffix(1)) : files
            return written.contains(where: RiskyRequest.isShellStartupFile) ? "a write to a shell startup file" : nil
        }

        // MARK: - git and GitHub

        private static func git(_ args: [String], workspace: String?) -> String? {
            let words = positional(args, valueFlags: ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"])
            guard let action = words.first, let at = args.firstIndex(of: action) else { return nil }
            let rest = Array(args[(at + 1)...]), names = positional(rest)
            let discards = "discarding uncommitted changes"
            switch action {
            case "reset": return has(rest, "--hard", "--merge", "--keep") ? "git reset --hard" : nil
            case "restore": return has(rest, "--staged") || hasShort(rest, "S") ? (has(rest, "--worktree") || hasShort(rest, "W") ? discards : nil) : discards
            case "checkout": return checkout(rest, workspace: workspace) ? discards : nil
            case "switch": return has(rest, "--discard-changes", "--force", "--force-create") || hasShort(rest, "fC") ? discards : nil
            case "stash": return ["drop", "clear"].contains(names.first ?? "") ? "deleting stashed changes" : nil
            case "branch": return has(rest, "--delete", "--force") || hasShort(rest, "dDf") ? "deleting or overwriting a branch" : nil
            case "tag": return has(rest, "--delete") || hasShort(rest, "d") ? "deleting a tag" : nil
            case "update-ref": return hasShort(rest, "d") ? "deleting a branch or tag" : nil
            case "worktree": return names.first == "remove" && (has(rest, "--force") || hasShort(rest, "f")) ? discards : nil
            case "reflog": return ["expire", "delete"].contains(names.first ?? "") ? "deleting git history" : nil
            case "gc", "prune": return action == "prune" || has(rest, "--prune") ? "deleting git history" : nil
            case "filter-branch", "filter-repo": return "rewriting git history"
            default: return nil
            }
        }

        /// `git checkout` switches branches or throws away edits to files, by what it is given.
        private static func checkout(_ args: [String], workspace: String?) -> Bool {
            if has(args, "--force", "--ours", "--theirs") || hasShort(args, "fB") { return true }
            if has(args, "--track", "--orphan", "--detach") || hasShort(args, "bt") { return false }
            if let dashes = args.firstIndex(of: "--") { return dashes + 1 < args.count }
            let names = positional(args)
            guard let first = names.first, names.count == 1 else { return names.count > 1 }
            if first == "." || first.hasPrefix("./") || first.hasPrefix("../") || first.contains("*") { return true }
            guard let workspace else { return false }
            return FileManager.default.fileExists(atPath: (expandTilde(workspace) as NSString).appendingPathComponent(first))
        }

        private static func gh(_ args: [String]) -> String? {
            guard positional(args).first == "api" else { return table("gh", args) }
            let method = value(args, "-X", "--method")?.uppercased()
            let sends = has(args, "--input", "--field", "--raw-field") || hasShort(args, "fF")
            if args.contains("graphql") { return args.contains { $0.contains("mutation") } ? "a change through the GitHub API" : nil }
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
            address.range(of: #"^(https?://)?(localhost|[a-z0-9.-]+\.localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\])([:/?]|$)"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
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
            guard let exec = args.firstIndex(where: { ["-exec", "-execdir", "-ok", "-okdir"].contains($0) }), exec + 1 < args.count else { return nil }
            let run = Array(args[(exec + 1)...])
            if programName(run[0]) == "rm" { return "a recursive delete" }
            let end = run.firstIndex { $0 == ";" || $0 == "+" } ?? run.endIndex
            return RiskyCommand.reason(run[..<end].map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " "),
                                       workspace: nil, depth: 1)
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
            let changes = ["delete", "terminate", "remove", "put", "create", "update", "run", "start", "stop", "reboot", "modify",
                           "attach", "detach", "publish", "send", "invoke", "deregister", "register", "revoke", "purge", "execute", "restore"]
            return changes.contains { action == $0 || action.hasPrefix($0 + "-") } ? "changing infrastructure" : nil
        }

        /// Subcommands by program: words in order, `|` between alternatives, `**` anywhere after.
        private static let subcommands: [String: [(path: String, why: String)]] = {
            let infrastructure = "changing infrastructure", deploy = "a deploy", publish = "publishing a package"
            var rules: [String: [(path: String, why: String)]] = [
                "gh": [("pr merge", "merging a pull request"), ("release create|edit|upload|delete|delete-asset", "a release"),
                       ("repo delete|archive|rename|edit", "deleting or changing a repository"), ("gist create|edit|delete", "an upload"),
                       ("workflow run", "running a GitHub workflow"), ("variable set|delete", "changing a repository's settings")],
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
                "az": [("** delete|create|update|purge|up", infrastructure), ("storage ** upload|upload-batch", "an upload")],
                "doctl": [("** delete|create|update|rm", infrastructure)],
                "supabase": [("db push|reset", infrastructure), ("migration repair", infrastructure), ("projects delete", infrastructure)],
                "prisma": [("migrate reset", "deleting data from a database"), ("db push", "changing a database")],
                "drizzle-kit": [("push|drop", "changing a database")],
                "rails": [("db:drop|db:reset|db:purge|db:truncate_all", "deleting data from a database")],
                "redis-cli": [("** flushall|flushdb", "deleting data from a database")],
                "docker": [("push", "an upload"), ("image push", "an upload")],
                "npm": [("publish|unpublish|deprecate", publish), ("dist-tag add|rm", publish)],
                "cargo": [("publish|yank", publish)], "gem": [("push|yank", publish)], "twine": [("upload", publish)],
                "poetry": [("publish", publish)], "uv": [("publish", publish)], "hatch": [("publish", publish)],
                "pod": [("trunk push", publish)], "changeset": [("publish", publish)], "lerna": [("publish", publish)],
                "goreleaser": [("release", "a release")], "semantic-release": [("", "a release")], "release-it": [("", "a release")],
                "eas": [("submit|update", "a release")], "expo": [("publish", "a release")],
                "altool": [("", "an upload")], "notarytool": [("submit", "an upload")], "xcrun": [("altool", "an upload"), ("notarytool submit", "an upload")],
                "gsutil": [("cp|mv|rm|rsync|rb", "an upload")], "rclone": [("copy|copyto|sync|move|moveto|delete|purge|rcat", "an upload")],
                "hf": [("upload|upload-large-folder", "an upload"), ("repo delete", "deleting or changing a repository")],
                "make": [("release|publish|ship|destroy|apply", "a release")],
            ]
            let aliases = ["ntl": "netlify", "flyctl": "fly", "sls": "serverless", "tofu": "terraform", "oc": "kubectl", "k": "kubectl",
                           "rake": "rails", "pnpm": "npm", "yarn": "npm", "bun": "npm", "podman": "docker", "huggingface-cli": "hf", "gmake": "make", "just": "make"]
            for (alias, program) in aliases { rules[alias] = rules[program] }
            for manager in ["npm", "pnpm", "yarn", "bun"] {
                rules[manager]?.append(("run|run-script release|publish|ship", "a release"))
                rules[manager]?.append(("npm publish", publish))
            }
            return rules
        }()

        private static let valueFlags: Set<String> = [
            "-R", "--repo", "-n", "--namespace", "--context", "--cluster", "--kubeconfig", "-f", "--filename", "--project", "--region",
            "--zone", "-C", "--prefix", "--cwd", "--dir", "-w", "--workspace", "--filter", "--access", "--tag", "--registry",
            "-s", "--service", "-e", "--environment", "-a", "--app", "-c", "--config", "--profile", "--stack", "-u", "-h", "-p", "-H",
        ]

        private static func table(_ program: String, _ args: [String]) -> String? {
            guard let rules = subcommands[program] else { return nil }
            // A rehearsal changes nothing.
            if args.contains(where: { $0 == "--dry-run" || ($0.hasPrefix("--dry-run=") && $0 != "--dry-run=none") }) { return nil }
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
    }
}
