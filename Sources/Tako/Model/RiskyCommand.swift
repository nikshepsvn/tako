import Foundation

/// Judges a shell line one command at a time: what `RiskyRequest`'s patterns can't see, because the
/// same words mean different things depending on which program they are given to.
enum RiskyCommand {
    /// Why the line needs the user's yes, or nil.
    static func reason(_ line: String, workspace: String?, depth: Int = 0) -> String? {
        guard depth < ShellCommands.depthLimit else { return "a command nested too deep to read" }
        let commands = ShellCommands.parse(line)
        for command in commands {
            if command.outputs.contains(where: RiskyRequest.isShellStartupFile) { return "a write to a shell startup file" }
            if let why = Checker(command: command, workspace: workspace, depth: depth).reason(command.words) { return why }
            if deletesRows(command, in: line) { return "deleting data from a database" }
        }
        return nil
    }

    private static let sqlClients: Set<String> = [
        "psql", "mysql", "mariadb", "sqlite3", "sqlcmd", "duckdb", "clickhouse-client", "clickhouse", "bq", "snowsql",
        "cockroach", "turso", "wrangler", "supabase", "prisma", "python", "python3", "node", "ruby", "php", "perl", "rails",
    ]

    /// SQL given to a database client. Piped in, it was written by a command before this one.
    private static func deletesRows(_ command: ShellCommand, in line: String) -> Bool {
        guard command.words.contains(where: { sqlClients.contains(programName($0)) }) else { return false }
        return deletesData(command.piped ? line : command.words.joined(separator: " ") + "\n" + (command.input ?? ""))
    }

    static func deletesData(_ text: String) -> Bool {
        text.range(of: #"\bdelete\s+from\s+\S|\btruncate\s+(table\s+)?["`\w]|\bdrop\s+(table|database|schema|view|index|column|materialized)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func programName(_ word: String) -> String { (word as NSString).lastPathComponent }

    // MARK: - Programs that run another

    /// The rest of the line is a command too: `env A=1 gh …`, `xargs rm`, `npx vercel`.
    private static let wrappers: Set<String> = [
        "env", "command", "builtin", "exec", "nohup", "nice", "time", "timeout", "gtimeout", "stdbuf", "caffeinate", "setsid",
        "doas", "xargs", "parallel", "watch", "entr", "ht", "npx", "pnpx", "bunx", "uvx", "pipx", "uv", "poetry", "bundle",
        "mise", "asdf", "direnv", "dotenv", "doppler", "op", "infisical", "ssh", "docker", "podman", "docker-compose", "devcontainer",
    ]
    private static let packageManagers: Set<String> = ["npm", "pnpm", "yarn", "bun"]
    /// Their arguments are package names, not commands.
    private static let packageCommands: Set<String> = [
        "install", "i", "ci", "add", "remove", "rm", "uninstall", "un", "update", "up", "upgrade", "info", "view", "show", "why",
        "ls", "list", "outdated", "link", "unlink", "config", "audit", "pack", "search", "create", "init",
    ]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
    /// Shell grammar that can come before a command.
    private static let keywords: Set<String> = ["if", "then", "elif", "else", "do", "while", "until", "!", "{", "}", "time"]

    private struct Checker {
        let command: ShellCommand
        let workspace: String?
        let depth: Int

        func reason(_ words: [String]) -> String? {
            let words = Array(words.drop { keywords.contains($0) || Self.isAssignment($0) })
            guard let first = words.first else { return nil }
            let program = programName(first), args = Array(words.dropFirst())
            if shells.contains(program) { return shellReason(args) }
            if program == "eval" { return script(args.joined(separator: " ")) }
            if program == "source" || program == "." { return nil }
            if wrappers.contains(program) {
                // `command -v gh` only asks where it is.
                if program == "command", args.first?.lowercased() == "-v" { return nil }
                if let why = suffixes(args) { return why }
            } else if packageManagers.contains(program), !packageCommands.contains(args.first { !$0.hasPrefix("-") } ?? "") {
                if let why = suffixes(args) { return why }
            }
            return Rules.reason(program, args, command: command, workspace: workspace)
        }

        private static func isAssignment(_ word: String) -> Bool {
            word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil
        }

        /// `bash -c "…"`, a heredoc or a pipe into a shell: what it is given is a script.
        private func shellReason(_ args: [String]) -> String? {
            if let flag = args.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }) {
                let rest = Array(args[(flag + 1)...])
                // Codex reports its command without the quotes, so the script may be every word left.
                return rest.first.flatMap(script) ?? (rest.count > 1 ? script(rest.joined(separator: " ")) : nil)
            }
            if let input = command.input { return script(input) }
            // `bash <(curl …)`: the script is another command's output.
            if args.contains(where: { $0.contains("$(…)") }) { return "running piped text in a shell" }
            return command.piped && !args.contains { !$0.hasPrefix("-") } ? "running piped text in a shell" : nil
        }

        private func script(_ text: String) -> String? { RiskyCommand.reason(text, workspace: workspace, depth: depth + 1) }

        /// Where the wrapped command starts depends on the wrapper's flags, so every later word is tried.
        private func suffixes(_ args: [String]) -> String? {
            for index in args.indices {
                if args[index].contains(where: \.isWhitespace), let why = script(args[index]) { return why }
                guard !args[index].hasPrefix("-") else { continue }
                // `npx vercel@latest` runs vercel.
                let program = programName(args[index]).split(separator: "@").first.map(String.init) ?? "", rest = Array(args[(index + 1)...])
                if shells.contains(program) { return shellReason(rest) }
                if let why = Rules.reason(program, rest, command: command, workspace: workspace) { return why }
            }
            return nil
        }
    }
}
