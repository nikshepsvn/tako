import Foundation

/// One command of a shell line: its words with the quotes removed, and where it reads and writes.
struct ShellCommand: Equatable {
    var words: [String] = []
    /// Files its output goes to (`> file`, `>> file`).
    var outputs: [String] = []
    /// Files it reads as its input (`< file`).
    var inputs: [String] = []
    /// Text handed to it inline: a heredoc's body, or a here-string.
    var input: String?
    /// That text can hold `$A`: its delimiter wasn't quoted.
    var expandsInput = false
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
    /// A quote, bracket or heredoc never closed, or nesting too deep: the split can't be trusted.
    private var isBroken = false

    static let depthLimit = 6

    static func parse(_ line: String) -> [ShellCommand] { read(line).commands }

    /// The commands, and whether the whole line was understood.
    static func read(_ line: String, depth: Int = 0) -> (commands: [ShellCommand], isWhole: Bool) {
        guard depth < depthLimit else { return ([], false) }
        var parser = ShellCommands(line)
        parser.run(depth: depth)
        return (parser.found + parser.nested, !parser.isBroken)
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
            case "(" where !inWord && peek(1) == "(" && skipArithmetic(): continue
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
        close()
    }

    /// Past the closing quote, which has to be there.
    private mutating func close() {
        if peek() == nil { isBroken = true }
        index += 1
    }

    /// `$'it\'s'`: here a backslash can hide the quote.
    private mutating func escapedQuoted() {
        inWord = true
        wordWasQuoted = true
        while let next = peek(), next != "'" {
            index += 1
            if next == "\\", let after = peek() { word.append(after == "n" ? "\n" : after); index += 1 } else { word.append(next) }
        }
        close()
    }

    private mutating func doubleQuoted(depth: Int) {
        inWord = true
        wordWasQuoted = true
        while let next = peek(), next != "\"" {
            if next == "\\", let after = peek(1), "$`\"\\\n".contains(after) {
                escaped()
            } else if next == "$" || next == "`" {
                substitution(depth: depth, inQuotes: true)
            } else {
                word.append(next)
                index += 1
            }
        }
        close()
    }

    /// `$(…)` and backticks are commands of their own; any other `$` is just text.
    private mutating func substitution(depth: Int, inQuotes: Bool = false) {
        if peek() == "`" {
            index += 1
            var inner = ""
            while let next = peek(), next != "`" {
                if next == "\\", let after = peek(1) { inner.append(after); index += 2 } else { inner.append(next); index += 1 }
            }
            close()
            nest(inner, depth: depth)
        } else if peek(1) == "(" {
            index += 2
            let inner = untilClosingParen(isArithmetic: peek() == "(")
            // `$((n + 1))` only counts.
            if inner.hasPrefix("("), inner.hasSuffix(")"), !inner.contains(where: { "$`;\n".contains($0) }) { word += "$(…)"; inWord = true; return }
            nest(inner, depth: depth)
        } else if peek(1) == "{" {
            braces(depth: depth)
        } else {
            index += 1
            // `$'…'` is a quoted string whose dollar isn't part of it.
            if !inQuotes, peek() == "'" { index += 1; escapedQuoted() } else if inQuotes || peek() != "\"" { append("$") }
        }
    }

    /// `${line%% #*}` is part of a word, whatever spaces, quotes and `#` it holds.
    private mutating func braces(depth: Int) {
        append("$"); append("{")
        index += 2
        while let next = peek(), next != "}" {
            if next == "$" || next == "`" { substitution(depth: depth, inQuotes: true) } else if next == "\\" { escaped() } else { append(next); index += 1 }
        }
        if peek() != nil { append("}") }
        close()
    }

    /// `(( n = 1 << 2 ))` counts; it opens no heredoc and runs nothing.
    private mutating func skipArithmetic() -> Bool {
        let start = index
        index += 1
        if skipToClosingParen(isArithmetic: true), text[index - 2] == ")", !text[start..<index].contains(where: { "`;\n".contains($0) }),
           !zip(text[start..<index], text[(start + 1)..<index]).contains(where: { $0 == "$" && $1 == "(" }) { return true }
        index = start
        return false
    }

    /// `isPiped`: `tee >(bash)` feeds what it runs.
    private mutating func nest(_ inner: String, depth: Int, isPiped: Bool = false) {
        var read = Self.read(inner, depth: depth + 1)
        if isPiped, !read.commands.isEmpty { read.commands[0].piped = true }
        nested += read.commands
        if !read.isWhole { isBroken = true }
        inWord = true
        word += "$(…)"
    }

    // MARK: - Finding the end of `$(…)`

    /// What is between the brackets. A quote, a comment or a heredoc in there can hold a `)` or a
    /// lone apostrophe of its own: `git commit -m "$(cat <<'EOF' … don't :) … EOF )"`.
    private mutating func untilClosingParen(isArithmetic: Bool = false) -> String {
        let start = index
        if skipToClosingParen(isArithmetic: isArithmetic) { return String(text[start..<(index - 1)]) }
        isBroken = true
        index = text.count
        return String(text[min(start, index)...])
    }

    private mutating func skipToClosingParen(isArithmetic: Bool = false) -> Bool {
        let start = index
        var depth = 1, startsWord = true
        var ends: [(end: String, strip: Bool)] = []
        while let next = peek() {
            let isStart = startsWord
            startsWord = next.isWhitespace || ";&|(".contains(next)
            index += 1
            switch next {
            case "\\": index += 1
            case "'", "`": if !skip(to: next) { return false }
            case "\"": if !skipDoubleQuoted() { return false }
            case "$" where peek() == "{": while let after = peek(), after != "}" { index += 1 }
            case "#" where isStart: while let after = peek(), after != "\n" { index += 1 }
            case "<" where !isArithmetic && peek() == "<":
                index += 1
                if peek() == "<" { index += 1 } else { ends.append(heredocEnd()) }
            case "\n":
                for heredoc in ends where readLines(until: heredoc.end, strip: heredoc.strip) == nil { return false }
                ends = []
            case "(": depth += 1
            // The bracket after a pattern: `case $x in a) …`.
            case ")" where depth == 1 && isInCase(from: start): continue
            case ")":
                depth -= 1
                if depth == 0 { return true }
            default: break
            }
        }
        return false
    }

    private func isInCase(from start: Int) -> Bool {
        let words = String(text[start..<(index - 1)]).split { $0.isWhitespace || $0 == ";" }
        return words.contains("case") && words.filter { $0 == "case" }.count > words.filter { $0 == "esac" }.count
    }

    private mutating func skip(to quote: Character) -> Bool {
        while let next = peek() {
            index += 1
            if next == quote { return true }
            if next == "\\", quote == "`" { index += 1 }
        }
        return false
    }

    private mutating func skipDoubleQuoted() -> Bool {
        while let next = peek() {
            index += 1
            if next == "\"" { return true }
            if next == "\\" { index += 1 }
            if next == "`", !skip(to: next) { return false }
            if next == "$", peek() == "(" {
                index += 1
                if !skipToClosingParen(isArithmetic: peek() == "(") { return false }
            }
        }
        return false
    }

    /// The word after `<<`, without its quotes.
    private mutating func heredocEnd() -> (end: String, strip: Bool) {
        let strip = peek() == "-"
        if strip { index += 1 }
        while peek() == " " || peek() == "\t" { index += 1 }
        var end = ""
        while let next = peek(), !next.isWhitespace, !";&|()<>".contains(next) {
            if !"'\"\\".contains(next) { end.append(next) }
            index += 1
        }
        return (end, strip)
    }

    /// The lines up to the one that is only `end`, or nil when it never comes.
    private mutating func readLines(until end: String, strip: Bool) -> [String]? {
        var body: [String] = []
        while index < text.count {
            var line = ""
            while let next = peek(), next != "\n" { line.append(next); index += 1 }
            index += 1
            if (strip ? String(line.drop { $0 == "\t" }) : line) == end { return body }
            body.append(line)
        }
        return nil
    }

    private mutating func redirect(depth: Int) {
        // `2>file`: the number names the stream, it isn't an argument.
        if inWord, !wordWasQuoted, word.allSatisfy(\.isNumber) { word = ""; inWord = false }
        endWord()
        let isOutput = peek() == ">"
        index += 1
        if peek() == "(" {
            index += 1
            nest(untilClosingParen(), depth: depth, isPiped: isOutput)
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
        case .input: if !word.allSatisfy(\.isNumber), word != "-", word != "/dev/null" { current.inputs.append(word) }
        case .hereString: (current.input, current.expandsInput) = (word, true)
        case .heredoc(let strip): heredocs.append((word, strip, wordWasQuoted, found.count))
        }
    }

    private mutating func endCommand() {
        endWord()
        target = .word
        let opensHeredoc = heredocs.contains { $0.command == found.count }
        // A pipe at the end of a line, or before a bracket or comment, still feeds the next command.
        if current.words.isEmpty, current.outputs.isEmpty, current.inputs.isEmpty, !opensHeredoc { return }
        found.append(current)
        current = ShellCommand()
    }

    /// The lines after a heredoc's command are its input, not commands.
    private mutating func readHeredocs(depth: Int) {
        for heredoc in heredocs {
            let start = index
            let body = readLines(until: heredoc.end, strip: heredoc.strip)
            if body == nil { isBroken = true }
            let input = body?.joined(separator: "\n") ?? String(text[min(start, text.count)...])
            if found.indices.contains(heredoc.command) {
                found[heredoc.command].input = input
                found[heredoc.command].expandsInput = !heredoc.quoted
            }
            // Unquoted, its `$(…)` still run.
            if !heredoc.quoted { readSubstitutions(in: input, depth: depth + 1) }
        }
        heredocs = []
    }

    private mutating func readSubstitutions(in body: String, depth: Int) {
        guard depth < Self.depthLimit else { isBroken = true; return }
        var parser = ShellCommands(body)
        while let next = parser.peek() {
            if next == "\\" {
                parser.index += 2
            } else if next == "$" || next == "`" {
                parser.substitution(depth: depth, inQuotes: true)
            } else {
                parser.index += 1
            }
        }
        nested += parser.nested
        if parser.isBroken { isBroken = true }
    }
}
