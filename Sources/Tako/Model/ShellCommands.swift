import Foundation

/// One command of a shell line: its words with the quotes removed, and where it reads and writes.
struct ShellCommand: Equatable {
    var words: [String] = []
    /// Files its output goes to (`> file`, `>> file`).
    var outputs: [String] = []
    /// Text handed to it inline: a heredoc's body, or a here-string.
    var input: String?
    /// It reads another command's output through a pipe.
    var piped = false
}

/// Splits a shell line into the commands it runs, so each is judged on its own: `make test && gh
/// pr merge 5` hides nothing behind the first. Covers `&&`, `||`, `;`, `|`, `&`, newlines,
/// subshells, `$(…)`, backticks, quotes, comments, redirects and heredocs. It expands nothing:
/// a command built from variables is only as readable as its text.
struct ShellCommands {
    private let text: [Character]
    private var index = 0
    private var found: [ShellCommand] = []
    /// Commands inside `$(…)` and backticks, which run too.
    private var nested: [ShellCommand] = []
    private var current = ShellCommand()
    private var word = ""
    /// The word exists even if empty (`""`), or holds something already.
    private var inWord = false
    private enum Target { case word, output, input, hereString, heredoc(strip: Bool) }
    private var target = Target.word
    private var wordWasQuoted = false
    private var heredocs: [(end: String, strip: Bool, quoted: Bool, command: Int)] = []

    static let depthLimit = 6

    static func parse(_ line: String, depth: Int = 0) -> [ShellCommand] {
        guard depth < depthLimit else { return [] }
        var parser = ShellCommands(line)
        parser.run(depth: depth)
        return parser.found + parser.nested
    }

    private init(_ line: String) { text = Array(line.replacingOccurrences(of: "\r\n", with: "\n")) }

    private func peek(_ ahead: Int = 0) -> Character? { index + ahead < text.count ? text[index + ahead] : nil }

    private mutating func run(depth: Int) {
        while let character = peek() {
            switch character {
            case "'": index += 1; singleQuoted()
            case "\"": index += 1; doubleQuoted(depth: depth)
            case "\\": escaped()
            case "`", "$": substitution(depth: depth)
            case "#" where !inWord: while let next = peek(), next != "\n" { index += 1 }
            case "<", ">": redirect(depth: depth)
            case "&" where peek(1) == ">": index += 1; redirect(depth: depth)
            case "\n": index += 1; endCommand(); readHeredocs(depth: depth)
            case ";", "(", ")": index += 1; endCommand()
            case "&": index += peek(1) == "&" ? 2 : 1; endCommand()
            case "|":
                let isOr = peek(1) == "|"
                index += isOr || peek(1) == "&" ? 2 : 1
                endCommand()
                current.piped = !isOr
            case " ", "\t": index += 1; endWord()
            default: append(character); index += 1
            }
        }
        endCommand()
        readHeredocs(depth: depth)
    }

    private mutating func append(_ character: Character) { word.append(character); inWord = true }

    private mutating func escaped() {
        index += 1
        guard let next = peek() else { return }
        index += 1
        // A backslash at the end of a line joins it to the next.
        if next != "\n" { append(next) }
    }

    private mutating func singleQuoted() {
        inWord = true
        wordWasQuoted = true
        while let next = peek(), next != "'" { word.append(next); index += 1 }
        index += 1
    }

    private mutating func doubleQuoted(depth: Int) {
        inWord = true
        wordWasQuoted = true
        while let next = peek(), next != "\"" {
            if next == "\\" { escaped() } else if next == "$" || next == "`" { substitution(depth: depth) } else { word.append(next); index += 1 }
        }
        index += 1
    }

    /// `$(…)` and backticks are commands of their own; any other `$` is just text.
    private mutating func substitution(depth: Int) {
        if peek() == "`" {
            index += 1
            var inner = ""
            while let next = peek(), next != "`" {
                if next == "\\", let after = peek(1) { inner.append(after); index += 2 } else { inner.append(next); index += 1 }
            }
            index += 1
            nest(inner, depth: depth)
        } else if peek(1) == "(" {
            index += 2
            nest(untilClosingParen(), depth: depth)
        } else {
            append("$")
            index += 1
            // `$'…'` is a quoted string whose dollar isn't part of it.
            if peek() == "'" || peek() == "\"" { word.removeLast() }
        }
    }

    private mutating func nest(_ inner: String, depth: Int) {
        nested += Self.parse(inner, depth: depth + 1)
        inWord = true
        word += "$(…)"
    }

    private mutating func untilClosingParen() -> String {
        var inner = "", depth = 1
        var quote: Character?
        while let next = peek() {
            index += 1
            if next == "\\", let after = peek(), quote != "'" { inner.append(next); inner.append(after); index += 1; continue }
            if let open = quote {
                if next == open { quote = nil }
            } else if next == "'" || next == "\"" {
                quote = next
            } else if next == "(" {
                depth += 1
            } else if next == ")" {
                depth -= 1
                if depth == 0 { return inner }
            }
            inner.append(next)
        }
        return inner
    }

    private mutating func redirect(depth: Int) {
        // `2>file`: the number names the stream, it isn't an argument.
        if inWord, !wordWasQuoted, word.allSatisfy(\.isNumber) { word = ""; inWord = false }
        endWord()
        let isOutput = peek() == ">"
        index += 1
        if peek() == "(" {
            index += 1
            nest(untilClosingParen(), depth: depth)
            return
        }
        if isOutput {
            if peek() == ">" || peek() == "|" { index += 1 }
            if peek() == "&" { index += 1 }
            target = .output
        } else if peek() == "<", peek(1) == "<" {
            index += 2
            target = .hereString
        } else if peek() == "<" {
            index += 1
            let strip = peek() == "-"
            if strip { index += 1 }
            target = .heredoc(strip: strip)
        } else {
            if peek() == "&" || peek() == ">" { index += 1 }
            target = .input
        }
    }

    private mutating func endWord() {
        guard inWord else { return }
        defer { word = ""; inWord = false; wordWasQuoted = false; target = .word }
        switch target {
        case .word: current.words.append(word)
        // `>&2` points at a stream, not a file.
        case .output: if !word.allSatisfy(\.isNumber), word != "-" { current.outputs.append(word) }
        case .input: break
        case .hereString: current.input = word
        case .heredoc(let strip): heredocs.append((word, strip, wordWasQuoted, found.count))
        }
    }

    private mutating func endCommand() {
        endWord()
        target = .word
        let opensHeredoc = heredocs.contains { $0.command == found.count }
        if !current.words.isEmpty || !current.outputs.isEmpty || opensHeredoc { found.append(current) }
        current = ShellCommand()
    }

    /// The lines after a heredoc's command are its input, not commands.
    private mutating func readHeredocs(depth: Int) {
        for heredoc in heredocs {
            var body: [String] = []
            while index < text.count {
                var line = ""
                while let next = peek(), next != "\n" { line.append(next); index += 1 }
                index += 1
                if (heredoc.strip ? String(line.drop { $0 == "\t" }) : line) == heredoc.end { break }
                body.append(line)
            }
            let input = body.joined(separator: "\n")
            if found.indices.contains(heredoc.command) { found[heredoc.command].input = input }
            // Unquoted, its `$(…)` still run.
            if !heredoc.quoted { nested += Self.substitutions(in: input, depth: depth + 1) }
        }
        heredocs = []
    }

    private static func substitutions(in body: String, depth: Int) -> [ShellCommand] {
        guard depth < depthLimit else { return [] }
        var parser = ShellCommands(body)
        while let next = parser.peek() {
            if next == "\\" { parser.index += 2 } else if next == "$" || next == "`" { parser.substitution(depth: depth) } else { parser.index += 1 }
        }
        return parser.nested
    }
}
