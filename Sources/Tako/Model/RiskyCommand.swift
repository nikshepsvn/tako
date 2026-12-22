import Foundation

/// Judges a shell line one command at a time, by the program, its subcommand and its flags: the
/// same words mean different things depending on which program they are given to.
///
/// It sees only the line. A script written by an earlier request and run by an ordinary name
/// (`bash scripts/check.sh`) can't be told from any other script.
enum RiskyCommand {
    /// Why the line needs the user's yes, or nil. A rule can only add a reason: what the parser
    /// finds ordinary goes through `Net`.
    static func reason(_ line: String, workspace: String?) -> String? {
        reason(line, work: Work(whole: line), place: Place(workspace: workspace), depth: 0)
    }

    private static let tooLong = "a command too long to check", tooDeep = "a command nested too deep to read", unclosed = "a command that can't be read to its end"
    /// Reasons that say nothing about a text that was no shell line to begin with.
    static let unread: Set<String> = [tooLong, tooDeep, unclosed]

    /// The request a line is part of, and what is left to spend on it: the text comes from an
    /// agent, and the app waits for the answer.
    final class Work {
        static let characters = 20_000, variables = 60
        let whole: String
        /// None of the words a file of secrets goes by is in it.
        let namesNoSecret: Bool
        private var steps = 1_500
        private let start = DispatchTime.now().uptimeNanoseconds
        private static let time: UInt64 = 400_000_000

        init(whole: String) {
            self.whole = whole
            namesNoSecret = whole.utf8.count > Self.characters
                || whole.range(of: #"\.env|\.ssh|\.aws|\.gnupg|\.kube|keychains|\.netrc|id_rsa|id_ed|secret|credential"#, options: [.regularExpression, .caseInsensitive]) == nil
        }

        /// Reading a text costs by its length.
        func read(_ text: String) -> Bool { spend(10 + text.utf8.count / 50) }

        /// False once there is nothing left.
        func spend(_ cost: Int = 1) -> Bool {
            steps -= cost
            return steps > 0 && DispatchTime.now().uptimeNanoseconds - start < Self.time
        }
    }

    static func reason(_ line: String, work: Work, place: Place, depth: Int) -> String? {
        guard line.utf8.count <= Work.characters, work.read(line) else { return tooLong }
        guard depth < ShellCommands.depthLimit else { return tooDeep }
        let reading = ShellCommands.read(line), commands = reading.commands
        if reading.isTooDeep { return tooDeep }
        let script = Script(commands: commands)
        guard commands.count <= ShellCommands.commandLimit, script.variables.count <= Work.variables else { return tooLong }
        var place = place, judged: [Judged] = []
        for (index, command) in commands.enumerated() {
            let texts = Judged(place: place)
            judged.append(texts)
            guard script.canFill(command.words), script.canFill(command.outputs + command.inputs) else { return tooLong }
            if let why = redirectReason(command, script, texts) { return why }
            for words in script.readings(of: command.words) {
                guard work.spend() else { return tooLong }
                let checker = Checker(command: command, index: index, script: script, work: work, judged: texts, place: place, depth: depth)
                if let why = checker.reason(words) { return why }
                place.follow(words)
            }
        }
        guard reading.isWhole else { return RiskyRequest.textReason(line) ?? unclosed }
        if runsDownloadInBlock(line, commands) { return "piping a download into a shell" }
        return Net.reason(line, reading, judged)
    }

    /// `curl … | (cd /tmp && bash)`: every command of a block reads what is piped into the block.
    private static func runsDownloadInBlock(_ line: String, _ commands: [ShellCommand]) -> Bool {
        /// Behind `exec`, `env A=1` and the like.
        func words(_ command: ShellCommand) -> [String] {
            Array(command.words.drop { keywords.contains($0) || isAssignment($0) || $0.hasPrefix("-") || Programs.wrappers.contains(Programs.name(of: $0)) })
        }
        func program(_ command: ShellCommand) -> String { words(command).first.map(Programs.name(of:)) ?? "" }
        guard let from = commands.firstIndex(where: { ["curl", "wget"].contains(program($0)) }),
              line.range(of: #"\|&?\s*([({]|(while|until|if|for)\b)"#, options: .regularExpression) != nil else { return false }
        return commands[(from + 1)...].contains { command in
            Programs.shells.union(Programs.interpreters).contains(program(command)) && words(command).dropFirst().allSatisfy { $0.hasPrefix("-") }
        }
    }

    private static func redirectReason(_ command: ShellCommand, _ script: Script, _ judged: Judged) -> String? {
        let outputs = script.readings(of: command.outputs).flatMap { $0 }, inputs = script.readings(of: command.inputs).flatMap { $0 }
        if outputs.contains(where: RiskyRequest.isShellStartupFile) { return "a write to a shell startup file" }
        if (outputs + inputs).contains(where: { Secrets.isFile($0, isPath: true) }) { return Secrets.why }
        if command.expandsInput, let input = command.input, Secrets.isExpanded(in: input) { return Secrets.why }
        // What a block is given goes to a command inside it: `{ psql; } <<EOF`.
        if let input = command.input, ["}", "done", "fi", nil].contains(command.words.first) {
            if let why = Code.reason(input) ?? (deletesData(input) ? Rules.deletesData : nil) { return why }
        }
        return outputs.contains(where: Rules.isDatabaseFile) ? Rules.deletesData : nil
    }

    static func deletesData(_ text: String) -> Bool {
        dataLoss.matches(text)
    }

    private static let dataLoss = Pattern(#"\bdelete\s+from\s+\S|\btruncate\s+(table\s+)?["`\w]|\bdrop\s+(table|database|schema|view|index|column|materialized)\b"#)

    static func programName(_ word: String) -> String { (word as NSString).lastPathComponent }

    /// Shell grammar that can come before a command.
    private static let keywords: Set<String> = ["if", "then", "elif", "else", "do", "while", "until", "!", "{", "}"]

    static func withoutPrefixes(_ words: [String]) -> [String] {
        Array(words.drop { keywords.contains($0) || isAssignment($0) })
    }

    static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.utf8.firstIndex(of: UInt8(ascii: "=")), let first = word.utf8.first, !(48...57).contains(first) else { return false }
        var name = word.utf8[..<equals]
        if name.last == UInt8(ascii: "+") { name = name.dropLast() }
        return !name.isEmpty && name.allSatisfy { $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    // MARK: - Where a command runs

    /// The agent's folder and the one the line has moved to, so `cd .. && rm -rf dist` isn't
    /// taken for the workspace's own dist.
    struct Place {
        let root: String
        /// Nil when nothing here can tell: another machine, or `cd "$SOMEWHERE"`.
        private(set) var folder: String?

        /// Without a workspace, relative paths are still the agent's own folder.
        init(workspace: String?) {
            root = workspace.map { (expandTilde($0) as NSString).standardizingPath } ?? "/(workspace)"
            folder = root
        }

        /// Another machine or container.
        var elsewhere: Place {
            var place = self
            place.folder = nil
            return place
        }

        mutating func follow(_ words: [String]) {
            let words = withoutPrefixes(words).drop { $0 == "builtin" || $0 == "command" }
            guard let program = words.first, program == "cd" || program == "pushd" else { return }
            folder = words.dropFirst().first { !$0.hasPrefix("-") }.flatMap(path)
        }

        /// The full path of a file named in the command.
        func path(_ name: String) -> String? {
            guard !name.contains("$"), let folder else { return nil }
            let full = name.hasPrefix("/") || name.hasPrefix("~") ? expandTilde(name) : folder + "/" + name
            return (full as NSString).standardizingPath
        }

        /// Its folders and name below the workspace, or nil when it is outside or is the workspace.
        func insideWorkspace(_ name: String) -> [String]? {
            guard let path = path(name), path.hasPrefix(root + "/") else { return nil }
            return path.dropFirst(root.count).split(separator: "/").map(String.init)
        }
    }

    // MARK: - What one command says about another

    struct Script {
        let commands: [ShellCommand]
        /// Files the line itself writes, by name: running one afterwards runs that text.
        let written: [String: String]
        /// Files the line writes, moves or downloads in a way their text can't be followed, by name, and by what.
        let made: [String: String]
        /// Every value each variable is given, since which one holds isn't worked out.
        let variables: [String: [String]]

        init(commands: [ShellCommand]) {
            self.commands = commands
            variables = Dictionary(commands.flatMap { Self.assigned($0.words) }, uniquingKeysWith: +)
            let makers: Set = ["tee", "mv", "cp", "curl", "wget"]
            made = commands.reduce(into: [:]) { files, command in
                let words = withoutPrefixes(command.words), program = words.first ?? ""
                for file in command.outputs + (makers.contains(program) ? words : []) where files[programName(file)] == nil { files[programName(file)] = program }
            }
            written = commands.reduce(into: [:]) { files, command in
                let words = withoutPrefixes(command.words)
                guard let program = words.first, ["cat", "echo", "printf", "tee"].contains(program) else { return }
                let text = command.input ?? words.dropFirst().joined(separator: "\n").replacingOccurrences(of: "\\n", with: "\n")
                for file in command.outputs + (program == "tee" ? Array(words.dropFirst()) : []) {
                    files[programName(file), default: ""] += text + "\n"
                }
            }
        }

        /// `A=1`, `export A=1`, and each turn of `for A in x y`.
        private static func assigned(_ words: [String]) -> [(String, [String])] {
            let declares: Set = ["export", "local", "declare", "typeset", "readonly"]
            let isDeclared = words.contains(where: declares.contains)
            let words = Array(words.drop { keywords.contains($0) || declares.contains($0) || (isDeclared && $0.hasPrefix("-")) })
            if words.count > 3, words[0] == "for", words[2] == "in" { return [(words[1], Array(words[3...]))] }
            return words.prefix(while: isAssignment).compactMap { word -> (String, [String])? in
                let parts = word.split(separator: "=", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], [parts[1]]) : nil
            }
        }

        /// The command with the variables set on this line filled in: `F=prod.db; rm $F`.
        func readings(of words: [String]) -> [[String]] {
            guard !variables.isEmpty, words.contains(where: { $0.contains("$") }) else { return [words] }
            return variables.reduce([words]) { readings, variable in
                guard words.contains(where: { $0.contains("$" + variable.key) || $0.contains("${" + variable.key + "}") }) else { return readings }
                guard readings.count * variable.value.count <= 100 else { return readings }
                let pattern = #"\$(\{"# + variable.key + #"\}|"# + variable.key + #"\b)"#
                return readings.flatMap { reading in variable.value.map { Self.fill(reading, pattern, $0) } }
            }
        }

        /// Each value of each variable makes a reading of its own.
        func canFill(_ words: [String]) -> Bool {
            guard words.count > 20 else { return true }
            let named = variables.filter { variable in words.contains { $0.contains("$" + variable.key) || $0.contains("${" + variable.key) } }
            return named.reduce(words.count) { min($0, 1_000_000) * max(1, $1.value.count) } <= 5_000
        }

        private static func fill(_ words: [String], _ pattern: String, _ value: String) -> [String] {
            words.flatMap { word -> [String] in
                // On its own, a variable's value is split into words again.
                if word.range(of: "^" + pattern + "$", options: .regularExpression) != nil { return value.split(separator: " ").map(String.init) }
                return [word.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: value), options: .regularExpression)]
            }
        }

        /// The first command of the pipeline that feeds the command at `index`.
        func source(of index: Int) -> ShellCommand? {
            var at = index
            while at > 0, commands[at].piped { at -= 1 }
            return at == index ? nil : commands[at]
        }

        /// What the pipe carries, when the line spells it out: `echo '…' | sh`.
        func pipedText(into index: Int) -> String? {
            guard let source = source(of: index) else { return nil }
            let words = withoutPrefixes(source.words)
            if let input = source.input { return input }
            return ["echo", "printf"].contains(words.first ?? "") ? words.dropFirst().joined(separator: " ") : nil
        }
    }

    // MARK: - One command

    private static let pipedShell = "running piped text in a shell"

    struct Checker {
        let command: ShellCommand
        let index: Int
        let script: Script
        let work: Work
        let judged: Judged
        var place: Place
        let depth: Int
        /// How many wrappers it is inside: `env nice time …`.
        var wraps = 0

        func reason(_ words: [String]) -> String? {
            let words = withoutPrefixes(words)
            guard let first = words.first else { return nil }
            let args = Array(words.dropFirst())
            if !work.namesNoSecret, let why = Secrets.reason(programName(first), args, source: script.source(of: index)) { return why }
            return judge(first, args)
        }

        private func run(_ text: String) -> String? {
            judged.texts.insert(text)
            guard judged.lines.insert(text).inserted else { return nil }
            return RiskyCommand.reason(text, work: work, place: place, depth: depth + 1)
        }

        /// A program and its arguments, whether typed first or handed to a wrapper.
        private func judge(_ word: String, _ args: [String]) -> String? {
            guard wraps < 12 else { return tooDeep }
            guard work.spend() else { return tooLong }
            var inner = self
            inner.wraps += 1
            return inner.decide(word, args)
        }

        private func decide(_ word: String, _ args: [String]) -> String? {
            // What runs is known only once it runs: `$CMD`, `$(which rm)`, xargs' `{}`.
            if word.contains("$") || word == "{}", let why = RiskyRequest.textReason(work.whole) { return why }
            let program = Programs.name(of: word)
            if Programs.shells.contains(program) { return shell(args) }
            if program == "eval" { return inline(args) }
            if program == "source" || program == "." { return args.first.flatMap { $0.hasPrefix("$(…)") ? inline([$0]) : file($0, []) } }
            if Programs.packageManagers.contains(program) { return package(program, args) }
            if Programs.interpreters.contains(program) { return interpreter(program, args) }
            if Programs.wrappers.contains(program), let why = wrapped(program, args) { return why }
            if let why = Rules.reason(program, args, command: command, place: place) ?? sql(program, args) { return why }
            if program == "git" { return Rules.commandsInGit(args).firstReason(run) }
            if program == "find" || program == "fd" { return Rules.commandsInFind(args).firstReason { judge($0[0], Array($0.dropFirst())) } }
            // `vim -c '!git push'`
            if ["vim", "vi", "nvim"].contains(program) { return args.filter { $0.contains("!") }.firstReason { run(String($0.drop { $0 != "!" }.dropFirst())) } }
            // They run later what they are given now.
            if ["at", "batch", "crontab"].contains(program), command.piped || command.input != nil { return RiskyRequest.textReason(work.whole) }
            if program == "awk" || program == "gawk" { return args.firstReason(code) }
            let isHost = program == "railway" || program == "heroku"
            return Programs.ordinary.contains(program) || (Programs.wrappers.contains(program) && !isHost) ? nil : unknown(word, args)
        }

        // MARK: Scripts

        /// `bash -c "…"`, a script file, a heredoc or a pipe into a shell.
        private func shell(_ args: [String]) -> String? {
            var rest = args[...], readsInput = false
            while let flag = rest.first, flag.hasPrefix("-") || flag.hasPrefix("+") {
                rest = rest.dropFirst()
                if flag == "--" { break }
                if flag == "-" { readsInput = true; break }
                if flag.hasPrefix("--") { if flag == "--rcfile" || flag == "--init-file" { rest = rest.dropFirst() }; continue }
                if flag.contains("c") { return inline(Array(rest)) }
                // `bash -n deploy.sh` only checks the grammar.
                if flag.contains("n") { return nil }
                if flag.contains("s") { readsInput = true }
                // `-euo pipefail`
                if flag.hasSuffix("o") { rest = rest.dropFirst() }
            }
            if let path = rest.first, !readsInput {
                // `bash <(curl …)`: the script is another command's output.
                return path.contains("$(…)") ? pipedShell : file(path, Array(rest.dropFirst()))
            }
            if let input = command.input { return run(input) }
            return command.piped || !command.inputs.isEmpty ? pipedShell : nil
        }

        /// Text run as a script. Codex reports its command without the quotes, so it may be every word.
        private func inline(_ args: [String]) -> String? {
            guard let first = args.first else { return nil }
            // `sh -c "$(curl …)"`, unlike `eval "$(ssh-agent)"`, runs what nobody has read.
            let unread: Set = ["curl", "wget", "base64", "cat", "gh"]
            if args.contains(where: { $0.contains("$(…)") }), first.hasPrefix("$(…)"),
               // `$(<setup.sh)` is a `cat` without the word.
               script.commands.contains(where: { $0.words.first.map { unread.contains(programName($0)) } ?? !$0.inputs.isEmpty }) { return pipedShell }
            if let why = run(first) { return why }
            if args.count > 1 {
                if let why = run(args.joined(separator: " ")) { return why }
                judged.texts.formUnion(args)
            }
            return sqlInside(first)
        }

        /// `sh -c 'psql' < drop.sql`: what the shell is given goes on to the client.
        private func sqlInside(_ text: String) -> String? {
            guard command.input != nil || command.piped || !command.inputs.isEmpty else { return nil }
            return ShellCommands.parse(text).firstReason { command in
                let words = withoutPrefixes(command.words)
                return words.first.flatMap { sql(programName($0), Array(words.dropFirst())) }
            }
        }

        /// A script run by its path. Its name is all there is to go by, unless this line wrote it.
        private func file(_ path: String, _ args: [String]) -> String? {
            let name = programName(path)
            if let text = script.written[name], let why = run(text) ?? code(text) { return why }
            if let maker = script.made[name] {
                if maker == "curl" || maker == "wget" { return "running a download nobody has read" }
                if let why = RiskyRequest.textReason(work.whole) { return why }
            }
            if let why = Rules.reason(name, args, command: command, place: place) { return why }
            // Any other flag, `--dry-run` too, does only what the script makes of it.
            return Rules.asksForHelp(args) ? nil : ScriptName.reason(ofFile: path)
        }

        /// Code in another language, given on the line: only its words and strings can be read.
        private func code(_ text: String) -> String? {
            judged.texts.insert(text)
            guard judged.codes.insert(text).inserted else { return nil }
            guard work.read(text) else { return tooLong }
            return Code.reason(text) ?? Code.commands(in: text).firstReason(run)
        }

        private func interpreter(_ program: String, _ args: [String]) -> String? {
            if let why = Rules.reason(program, args, command: command, place: place) ?? sql(program, args) { return why }
            var rest = args[...]
            if program == "deno", let action = rest.first {
                rest = rest.dropFirst()
                if action == "eval" { return rest.firstReason(code) }
                if action != "run" { return action == "task" ? Rules.runner("deno", Array(rest)) : nil }
            }
            while let flag = rest.first, flag.hasPrefix("-"), flag != "-" {
                rest = rest.dropFirst()
                if program == "python", flag == "-m" { return rest.first.flatMap { judge($0, Array(rest.dropFirst())) } }
                if program == "python", flag.hasPrefix("-c"), flag.count > 2 { return code(String(flag.dropFirst(2))) }
                if flag.hasPrefix("--eval=") || flag.hasPrefix("--print=") { return code(flag) }
                if Programs.givesCode(program, flag) { return rest.firstReason(code) }
                if program == "node", flag == "--check" || flag == "-c" { return nil }
                if program == "node", flag == "--run" { return rest.first.flatMap { ScriptName.reason($0) } }
                if Programs.interpreterValueFlags.contains(flag) { rest = rest.dropFirst() }
            }
            if let path = rest.first, path != "-" { return file(path, Array(rest.dropFirst())) }
            if let text = command.input ?? script.pipedText(into: index) { return code(text) }
            return command.piped || !command.inputs.isEmpty ? "running piped text as code" : nil
        }

        // MARK: Programs that run another

        /// npm, pnpm, yarn and bun: their own commands, a package's script, or an installed program.
        private func package(_ program: String, _ args: [String]) -> String? {
            if let why = Rules.reason(program, args, command: command, place: place) { return why }
            var words = Rules.withoutFlags(args, values: Programs.packageFlags(program))
            while let first = words.first, ["workspace", "workspaces", "foreach", "recursive", "multi", "m"].contains(first) {
                words.removeFirst(first == "workspace" ? min(2, words.count) : 1)
            }
            guard let action = words.first else { return nil }
            let rest = args.firstIndex(of: action).map { Array(args[($0 + 1)...]) } ?? []
            if ["exec", "dlx", "x"].contains(action) {
                var inner = self
                inner.place = Rules.moved(place, by: args)
                return inner.wrapped(program, rest)
            }
            if ["run", "run-script", "rum"].contains(action) {
                guard let name = words.dropFirst().first else { return nil }
                return name.contains("/") ? file(name, []) : ScriptName.reason(name)
            }
            // Only npm needs `run`: `yarn release` runs the script, `yarn vercel` the program.
            guard program != "npm", !Programs.packageCommands.contains(action) else { return nil }
            if program == "bun", args.contains(where: { $0 == "-e" || $0 == "--eval" }) { return args.firstReason(code) }
            return (ScriptName.isPath(action) ? nil : ScriptName.reason(action)) ?? judge(action, rest)
        }

        /// The rest of the line is a command too: `env A=1 gh …`, `xargs rm`, `npx vercel`. Where it
        /// starts depends on the wrapper's flags, so every later word is tried.
        private func wrapped(_ wrapper: String, _ args: [String]) -> String? {
            // `command -v gh` only asks where it is.
            if wrapper == "command", args.first?.lowercased() == "-v" { return nil }
            var inner = self
            inner.place = Rules.moved(place, by: args)
            let isRemote = wrapper == "ssh", isContainer = Programs.containers.contains(wrapper)
            if !Self.runsMore(wrapper, args) { return nil }
            if isRemote || isContainer { inner.place = place.elsewhere }
            if isRemote {
                if let input = command.input, let why = inner.run(input) { return why }
                if command.piped || !command.inputs.isEmpty { return "sending data to another machine" }
            }
            var isFirst = true
            for (index, word) in args.enumerated() {
                if word.contains(where: \.isWhitespace), let why = inner.run(word) { return why }
                if word.hasPrefix("-") || isAssignment(word) || Programs.wrapperWords.contains(word) || word.first?.isNumber == true { continue }
                let rest = Array(args[(index + 1)...]), program = programName(word)
                // The host, or an image or service, is no program.
                let isTarget = isFirst && (isRemote || isContainer)
                if isFirst || Programs.isKnown(program) || ScriptName.isPath(word) {
                    if !isTarget || Programs.isKnown(program), let why = inner.judge(word, rest) { return why }
                }
                // A wrapper inside this one has tried the rest already; again would double the work each time.
                if Programs.packageManagers.contains(program) || (Programs.wrappers.contains(program) && Self.runsMore(program, rest)) { return nil }
                // What an ordinary program is given is its own business: `npx prettier git push`.
                if !isRemote, !isContainer, Programs.ordinary.contains(program) { return nil }
                isFirst = false
            }
            return nil
        }

        /// `docker` and `uv` are wrappers only with `run` or `exec`.
        private static func runsMore(_ wrapper: String, _ args: [String]) -> Bool {
            guard Programs.containers.contains(wrapper) || Programs.needsRun.contains(wrapper) else { return true }
            return args.contains { $0 == "run" || $0 == "exec" }
        }

        /// A program nothing here knows. Its first words are read as a subcommand and the rest as a
        /// command it might run, which can ask once too often.
        private func unknown(_ word: String, _ args: [String]) -> String? {
            if Rules.asksForHelp(args) { return nil }
            if let why = file(word, args) { return why }
            if let input = command.input, let why = Code.reason(input) { return why }
            if let why = args.filter({ $0.contains(where: \.isWhitespace) }).firstReason({ run($0) ?? code($0) }) { return why }
            if let why = ScriptName.reason(ofSubcommands: Rules.withoutFlags(args)) { return why }
            for (index, arg) in args.enumerated() where Rules.names.contains(programName(arg)) && index + 1 < args.count {
                if let why = Rules.reason(programName(arg), Array(args[(index + 1)...]), command: command, place: place) { return why }
            }
            return nil
        }

        // MARK: SQL

        /// SQL given to a database client, on the line, through a pipe or from a file.
        private func sql(_ program: String, _ args: [String]) -> String? {
            if Rules.runsSQLFile(program, args) { return Rules.unreadSQL }
            guard Programs.sqlClients.contains(program) || Programs.interpreters.contains(program) else { return nil }
            let text = args.joined(separator: " ") + "\n" + (command.input ?? "")
            if RiskyCommand.deletesData(text) { return Rules.deletesData }
            guard Programs.sqlClients.contains(program) else { return nil }
            if text.range(of: #"(^|[\s;])(\\ir?|\.read|source)\s"#, options: .regularExpression) != nil || !command.inputs.isEmpty { return Rules.unreadSQL }
            // With a query on the line, the pipe only brings its data.
            guard command.piped, command.input == nil, !Rules.has(args, "-c", "-e", "--command", "--execute") else { return nil }
            guard let piped = script.pipedText(into: index) else { return Rules.unreadSQL }
            return RiskyCommand.deletesData(piped) ? Rules.deletesData : nil
        }
    }
}
