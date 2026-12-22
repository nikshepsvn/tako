import Foundation

extension RiskyCommand {
    /// The check behind the parser. A line whose commands all look ordinary is still read for the
    /// words of `RiskyRequest.patterns`, with only the text blanked out that is known to do nothing
    /// where it stands: a commit message, a pattern to search for, a file's name. So what the
    /// parser misses or loses asks, and every excuse is one written here.
    enum Net {
        static func reason(_ line: String, _ reading: ShellCommands.Reading, _ judged: [Judged]) -> String? {
            guard wordsReason(line) != nil else { return nil }
            let text = ShellCommands.characters(of: line)
            var blank = [Bool](repeating: false, count: text.count)
            func set(_ span: Range<Int>, _ value: Bool) { for index in span.clamped(to: 0..<text.count) { blank[index] = value } }

            // A `#` in a test may be no comment, whatever the parser made of it.
            if !line.contains("[[") { reading.comments.forEach { set($0, true) } }
            // The commands inside a `$(…)` come after the one it is part of, and excuse themselves.
            // What they print is part of that one's text: `git commit -m "$(cat <<EOF …)"`.
            var quiet: [Range<Int>] = []
            for (index, command) in reading.commands.enumerated() {
                let excuses = Excuses(command: command, index: index, commands: reading.commands, line: line, judged: judged[index],
                                      isInText: command.isNested && command.spans.first.map { span in quiet.contains { !span.isEmpty && $0.contains(span.lowerBound) } } == true)
                for (span, value) in excuses.spans() {
                    set(span, true)
                    if value.contains("$(…)") || (command.expandsInput && span == command.inputSpan) {
                        for inner in reading.substitutions where inner.lowerBound >= span.lowerBound && inner.upperBound <= span.upperBound {
                            set(inner, false)
                            if !judged[index].texts.contains(value) { quiet.append(inner) }
                        }
                    }
                }
            }
            return wordsReason(String(zip(text, blank).map { $1 ? "_" : $0 }))
        }

        /// Also as `printf` would write it: in `'all:\\n\\tgit push'` the letter of the `\\t` hides the word behind it.
        private static func wordsReason(_ text: String) -> String? {
            if let why = RiskyRequest.textReason(text) { return why }
            guard text.contains("\\") else { return nil }
            return RiskyRequest.textReason(text.replacingOccurrences(of: #"\\[nrt]"#, with: " ", options: .regularExpression))
        }
    }

    /// What the rules read of one command: the texts they judged as a script or as code, and where it runs.
    final class Judged {
        var texts: Set<String> = []
        /// The ones among them already read as a shell line.
        var lines: Set<String> = []
        /// And as code.
        var codes: Set<String> = []
        let place: Place
        init(place: Place) { self.place = place }
    }

    /// Which parts of an ordinary command do nothing but name or say something.
    private struct Excuses {
        let command: ShellCommand
        let index: Int
        let commands: [ShellCommand]
        let line: String
        let judged: Judged
        /// It runs for a `$(…)` inside text that is itself excused.
        let isInText: Bool

        func spans() -> [(Range<Int>, String)] {
            let words = command.words
            var spans = words.count == command.spans.count ? inertWords(words).map { (command.spans[$0], words[$0]) } : []
            for (word, span) in zip(words, command.spans) where isAssignment(word) {
                // The name of a variable, not its value.
                let name = word.prefix { $0 != "=" }.count
                if span.count >= name { spans.append((span.lowerBound..<(span.lowerBound + name), "")) }
            }
            if command.outputs.count + command.inputs.count == command.fileSpans.count,
               (command.outputs + command.inputs).allSatisfy({ !Secrets.isFile($0, isPath: true) }) {
                spans += command.fileSpans.map { ($0, "") }
            }
            if let input = command.input, isJudgedScript(input) || isInertInput(input) { spans.append((command.inputSpan, input)) }
            return spans
        }

        // MARK: Words

        /// Read as a script of its own, with its own net. Code in another language has none: its words count.
        private func isJudgedScript(_ text: String) -> Bool { judged.texts.contains(text) && !judged.codes.contains(text) }

        private func inertWords(_ words: [String]) -> Set<Int> {
            var inert = Set(words.indices.filter { isJudgedScript(words[$0]) || isTestFile(words[$0]) })
            let start = words.count - withoutPrefixes(words).count
            guard let (program, first) = Self.effective(words, from: start) else { return inert }
            let args = Array(words[first...]), all = Set(first..<words.count), whole = Set(start..<words.count)
            /// Names of files, branches and the like, except of a file that holds secrets.
            let names = all.filter { !Secrets.isFile(words[$0], isPath: !Programs.devTools.contains(program)) }
            func shifted(_ indices: Set<Int>) -> Set<Int> { Set(indices.map { $0 + first }) }

            if Rules.asksForHelp(args) || (args.last == "--help" && Rules.explains(program)) { return whole }
            switch program {
            case "git": inert.formUnion(shifted(git(args)))
            case "gh", "glab": inert.formUnion(shifted(github(program, args)))
            case "echo", "printf": if isOnlyShown || goesToQuietFile(args.joined(separator: "\n")) { inert.formUnion(all) }
            case "rm", "rimraf":
                // Folders a tool makes again: `Rules.delete` has looked at each.
                let isJudged = Rules.reason(program, args, command: command, place: Rules.moved(judged.place, by: Array(words[start..<first]))) == nil
                inert.formUnion(isJudged && !args.isEmpty ? (names.count == all.count ? whole : names) : [])
            case "find", "fd": if Rules.commandsInFind(args).isEmpty, !args.contains(where: { $0.hasPrefix("--exec") }) { inert.formUnion(names) }
            // `system("…")` and `print | "…"` run what they are given.
            case "awk", "gawk": inert.formUnion(names.filter { index in !["system", "getline", "|", "@"].contains { words[index].contains($0) } })
            // What runs in the folder goes by a name that says less than the folder's.
            case "cd", "pushd": if commands.indices.allSatisfy({ $0 == index || onlyReads(commands[$0]) }) { inert.formUnion(all) }
            case "vim", "vi", "nvim": inert.formUnion(names.filter { !words[$0].contains("!") && !words[$0].hasPrefix("+") && !Self.couldRun(words[$0]) })
            case "curl", "wget": inert.formUnion(names.filter { words[$0].contains("://") })
            case "ssh": inert.formUnion(names.filter { words[$0].range(of: #"^[\w.-]+@[\w.-]+$"#, options: .regularExpression) != nil })
            case "npm", "pnpm", "yarn", "bun": inert.formUnion(shifted(package(program, args)))
            case "cargo", "go", "swift":
                if ["test", "build", "check", "vet", "fmt", "clippy", "bench", "add", "doc", "get"].contains(args.first ?? "") { inert.formUnion(names) }
                if program == "cargo", args.first == "publish", Rules.isRehearsal(args) { return whole }
            case "docker", "podman", "docker-compose", "kubectl", "oc", "k", "helm": if onlyLooks(program, args) { inert.formUnion(names) }
            case "make", "gmake", "just": if Rules.isRehearsal(args) || Rules.onlyPrints(args) { inert.formUnion(names) }
            case "uv", "poetry", "pipx": if ["add", "remove", "install"].contains(args.first ?? "") { inert.formUnion(names) }
            case "sh", "bash", "zsh", "dash", "ksh", "python", "node", "ruby", "tsx":
                if Rules.asksForHelp(Array(args.dropFirst())) { return whole }
                let checks = program == "node" ? ["--check", "-c"] : program == "python" ? [] : ["-n"]
                if checks.contains(args.first ?? "") { inert.formUnion(names) }
            default:
                if Programs.searches.contains(program) { inert.formUnion(shifted(search(args))) }
                if program != "pushd", Programs.namesOnly.contains(program) { inert.formUnion(all) } else if Programs.fileTools.contains(program) {
                    let isEditor = program == "sed" || program == "gsed", isCode = program == "jq" || program == "yq"
                    inert.formUnion(names.filter { isCode || !Self.couldRun(words[$0]) || (isEditor && Self.onlyEdits(words[$0])) })
                }
            }
            return inert
        }

        /// A command in one word, as in `sort --compress-program='…'` or `man -P '…'`: a name has no spaces.
        private static func couldRun(_ word: String) -> Bool { word.contains(where: \.isWhitespace) }

        /// `s/a b/c d/g`, `/a b/d`: sed's `e` runs what follows it, and what it has put together.
        private static func onlyEdits(_ script: String) -> Bool { edits.matches(script) }
        private static let edits = Pattern(#"^([0-9]+|\$)?(s([/|#,])[^\n;]*\3[gpI0-9]*|/[^\n;]*/[dp])$"#)

        private func isTestFile(_ word: String) -> Bool { ScriptName.isTest(programName(word)) }

        /// The program a wrapper runs, and where its arguments start: `npx eslint`, `python -m pytest`.
        private static func effective(_ words: [String], from start: Int) -> (program: String, first: Int)? {
            var at = start
            while at < words.count {
                let program = Programs.name(of: words[at])
                if program == "command", at + 1 < words.count, words[at + 1].lowercased() == "-v" { return ("which", at + 2) }
                guard let next = inner(program, words, at + 1), next < words.count else { return (program, at + 1) }
                at = next
            }
            return nil
        }

        private static func inner(_ program: String, _ words: [String], _ start: Int) -> Int? {
            if program == "python" { return start < words.count && words[start] == "-m" ? start + 1 : nil }
            if Programs.packageManagers.contains(program) || Programs.needsRun.contains(program) {
                return start < words.count && ["exec", "dlx", "x", "run"].contains(words[start]) && !(words[start] == "run" && Programs.packageManagers.contains(program)) ? start + 1 : nil
            }
            guard Programs.plainWrappers.contains(program) else { return nil }
            var next = start
            while next < words.count, words[next].hasPrefix("-") || isAssignment(words[next]) || words[next].first?.isNumber == true || ["{}", "heavy"].contains(words[next]) {
                if words[next] == "-C" { next += 2; continue }
                // The next word is this flag's, and could be taken for the program.
                if ["-p", "--package", "-c", "--call", "-S", "-u"].contains(words[next]) { return nil }
                next += 1
            }
            return next
        }

        // MARK: Programs with subcommands

        /// Work inside the repository: what follows is branches, files and messages.
        private static let localGit: Set<String> = [
            "add", "am", "apply", "blame", "branch", "checkout", "cherry-pick", "commit", "describe", "diff", "fetch", "for-each-ref", "format-patch",
            "init", "log", "ls-files", "ls-remote", "ls-tree", "merge", "merge-base", "mv", "pull", "reflog", "remote", "restore", "rev-list", "rev-parse",
            "revert", "shortlog", "show", "show-ref", "stash", "status", "switch", "tag", "worktree", "check-ignore", "cat-file", "clone", "grep",
        ]

        private func git(_ args: [String]) -> Set<Int> {
            guard let at = Rules.gitAction(args) else { return [] }
            var inert = Secrets.textValues("git", args)
            for index in 0..<at where index > 0 && args[index - 1] == "-C" { inert.insert(index) }
            let after = Set((at + 1)..<max(at + 1, args.count))
            switch args[at] {
            // Judged already: only what is in the index, or only a rehearsal.
            case "rm", "clean": inert.formUnion(after.union([at]))
            case "grep": inert.formUnion(search(Array(args[(at + 1)...])).map { $0 + at + 1 })
            case "check-ignore": inert.formUnion(after)
            default: break
            }
            let opens = ["add", "show", "diff", "blame", "cat-file", "log", "grep", "mv"].contains(args[at])
            // `git log -S 'git push'` looks for it.
            if ["log", "diff", "show"].contains(args[at]) { inert.formUnion(after.filter { ["-S", "-G"].contains(args[$0 - 1]) }) }
            if Self.localGit.contains(args[at]) { inert.formUnion(after.filter { !Secrets.isFile(args[$0], isPath: opens) && !Self.couldRun(args[$0]) }) }
            return inert
        }

        private func github(_ program: String, _ args: [String]) -> Set<Int> {
            let words = Rules.withoutFlags(args), texts = Secrets.textValues(program, args)
            if words.first == "secret", words.dropFirst().first == "list" { return Set(args.indices) }
            guard ["pr", "mr", "issue", "run", "release", "api", "repo", "workflow", "label", "search", "browse"].contains(words.first ?? "") else { return texts }
            // These start a job, by its name or by a label.
            if ["run", "workflow"].contains(words.first ?? ""), !["view", "list", "watch", "download"].contains(words.dropFirst().first ?? "") { return texts }
            return texts.union(args.indices.filter { !Secrets.isFile(args[$0], isPath: true) && !($0 > 0 && ["--add-label", "--label", "-l"].contains(args[$0 - 1])) })
        }

        private func package(_ program: String, _ args: [String]) -> Set<Int> {
            if args.contains("publish"), Rules.isRehearsal(args) { return Set(args.indices) }
            let words = Rules.withoutFlags(args, values: Programs.packageFlags(program))
            let isRun = ["run", "run-script"].contains(words.first ?? ""), name = (isRun ? words.dropFirst().first : words.first) ?? ""
            var inert = Set(args.indices.dropFirst().filter { ["--filter", "-F"].contains(args[$0 - 1]) })
            // `npm run test:deploy`, `pnpm test deploy`, `npm install deploy-lib`
            if ScriptName.isOrdinaryKind(name) || (!isRun && (Programs.packageCommands.contains(name) || name == "t")) {
                // A script does what its folder's project makes of it, as after `cd deploy`.
                let folders = Programs.packageCommands.contains(name) ? [] : ["-C", "--prefix", "--dir", "--cwd"]
                inert.formUnion(args.indices.filter { !Secrets.isFile(args[$0], isPath: true) && !($0 > 0 && folders.contains(args[$0 - 1])) })
            }
            return inert
        }

        private func onlyLooks(_ program: String, _ args: [String]) -> Bool {
            let words = Rules.withoutFlags(args), first = words.first ?? "", second = words.dropFirst().first ?? ""
            switch program {
            case "helm": return ["list", "ls", "template", "lint", "status", "history", "show"].contains(first)
            case "kubectl", "oc", "k": return ["get", "logs", "describe", "top", "explain"].contains(first) || (first == "rollout" && ["status", "history"].contains(second))
            default:
                let action = first == "compose" ? second : first
                return ["build", "images", "ps", "logs", "inspect", "config", "pull", "tag", "stats", "port"].contains(action)
            }
        }

        /// What a search looks for, and what it leaves out.
        private func search(_ args: [String]) -> Set<Int> {
            // ripgrep runs this one on every file.
            if args.contains(where: { $0.hasPrefix("--pre") && !$0.hasPrefix("--pretty") }) { return [] }
            var inert = Set(args.indices.filter { args[$0].hasPrefix("!") || args[$0].contains("=!") || args[$0].hasPrefix("--exclude") || args[$0].hasPrefix("--ignore") })
            let patterns = args.indices.dropFirst().filter { ["-e", "--regexp"].contains(args[$0 - 1]) }
            inert.formUnion(patterns.isEmpty ? args.indices.filter { !args[$0].hasPrefix("-") }.prefix(1).map { $0 } : patterns)
            return inert
        }

        // MARK: Text that is shown or written

        /// Printed for the reader, and given to nothing that could run it.
        private var isOnlyShown: Bool {
            guard !command.isNested || isInText, command.outputs.allSatisfy({ $0.hasPrefix("/dev/") }) else { return false }
            // `exec > Makefile` sends there what every later command prints.
            guard !commands.contains(where: { $0.words.first == "exec" && !$0.outputs.isEmpty }) else { return false }
            // In a block, the pipe or the file can come after the closing bracket.
            let isGrouped = line.contains("(") || commands.contains { ["{", "}", "done", "fi", "esac"].contains($0.words.first) }
            let rest = commands[(index + 1)...], readers = isGrouped ? rest.filter(\.piped) : Array(rest.prefix(while: \.piped))
            let isBlockSaved = isGrouped && rest.contains { ["}", "done", "fi", "esac", nil].contains($0.words.first) && !$0.outputs.isEmpty }
            return !isBlockSaved && readers.allSatisfy { reader in
                Self.isPlainReader(reader) && reader.outputs.isEmpty
            }
        }

        /// They show or count what they are given and can start nothing with it, unlike `awk`, `sed` and `less`.
        private static let plainReaders: Set<String> = [
            "cat", "bat", "head", "tail", "grep", "egrep", "fgrep", "rg", "wc", "sort", "uniq", "cut", "tr", "jq", "column", "fold", "nl", "pbcopy", "diff", "cmp",
        ]
        private static func isPlainReader(_ command: ShellCommand) -> Bool {
            withoutPrefixes(command.words).first.map(Programs.name(of:)).map(plainReaders.contains) == true
        }

        /// Runs nothing out of the folder it is in.
        private func onlyReads(_ other: ShellCommand) -> Bool {
            guard let first = withoutPrefixes(other.words).first else { return true }
            let program = Programs.name(of: first)
            return !first.contains("/") && (Self.plainReaders.contains(program) || Programs.namesOnly.contains(program) || ["git", "gh", "echo", "sed", "find"].contains(program))
        }

        /// A heredoc for a commit message, for the screen, or for a document.
        private func isInertInput(_ input: String) -> Bool {
            guard let (program, first) = Self.effective(command.words, from: command.words.count - withoutPrefixes(command.words).count) else { return false }
            let args = Array(command.words[first...])
            if program == "git" || program == "gh" { return Rules.reason(program, args, command: command, place: judged.place) == nil && args.contains("-") }
            return program == "cat" && (isOnlyShown || goesToQuietFile(input))
        }

        private static let quietNames: Set<String> = [".gitignore", ".dockerignore", ".npmignore", ".prettierignore", ".eslintignore", "license", "changelog", "readme"]
        private static let quietKinds: Set<String> = ["md", "mdx", "txt", "rst", "adoc", "html", "css", "scss", "csv", "log", "svg"]
        private static let codeKinds: Set<String> = [
            "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "swift", "go", "rs", "java", "kt", "rb", "c", "h", "cpp", "hpp", "m", "mm", "cs", "vue", "svelte", "sol",
        ]

        /// Written into a document or a source file that nothing else on the line runs. A shell
        /// script, a Makefile or a git hook is asked about: it runs later by a name that says nothing.
        private func goesToQuietFile(_ text: String) -> Bool {
            guard !command.isNested, !command.outputs.isEmpty, commands.indices.contains(index + 1) ? !commands[index + 1].piped : true else { return false }
            // `cat > conftest.py …; pytest` runs it without a word about it.
            guard commands.indices.allSatisfy({ $0 == index || onlyReads(commands[$0]) || ["mkdir", "chmod"].contains(commands[$0].words.first ?? "") }) else { return false }
            return command.outputs.allSatisfy { file in
                let name = programName(file).lowercased(), kind = (name as NSString).pathExtension
                let isUsed = commands.enumerated().contains { other, command in
                    other != index && (command.words + command.inputs).contains { $0.lowercased().contains(name) }
                        && !Self.isPlainReader(command) && command.words.first != "git"
                }
                guard !name.isEmpty, !isUsed, !file.contains(".git/") else { return false }
                return Self.quietNames.contains(name) || Self.quietKinds.contains(kind) || (Self.codeKinds.contains(kind) && Code.reason(text) == nil)
            }
        }
    }
}
