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
    /// It ran inside `$(…)`, so what it prints goes back into the line.
    var isNested = false
    /// Where its words, its redirects' files and its inline text stand in the line, as character
    /// offsets. Empty for a word whose place isn't known, inside backticks.
    var spans: [Range<Int>] = []
    var fileSpans: [Range<Int>] = []
    var inputSpan = 0..<0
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

    /// What counts from the start of the line, when this text is part of one.
    private let base: Int?
    private var wordStart = 0, wordEnd = 0
    private var comments: [Range<Int>] = [], substitutions: [Range<Int>] = []
    private var isTooDeep = false, brackets = 0, arithmeticTries = 0

    /// Deeper than anyone types, and shallow enough for any thread's stack.
    static let depthLimit = 6, bracketLimit = 40
    /// More commands than anyone types on one line. It stops there, with one too many.
    static let commandLimit = 300

    static func parse(_ line: String) -> [ShellCommand] { read(line).commands }

    struct Reading {
        var commands: [ShellCommand] = []
        /// The whole line was understood.
        var isWhole = true
        /// It gave up on brackets inside brackets.
        var isTooDeep = false
        var comments: [Range<Int>] = []
        /// Each `$(…)`, whose own commands are in `commands` too.
        var substitutions: [Range<Int>] = []
    }

    static func read(_ line: String) -> Reading { read(line, depth: 0, base: 0) }

    private static func read(_ line: String, depth: Int, base: Int?) -> Reading {
        guard depth < depthLimit else { return Reading(isWhole: false, isTooDeep: true) }
        var parser = ShellCommands(line, base: base)
        parser.run(depth: depth)
        return Reading(commands: parser.found + parser.nested, isWhole: !parser.isBroken, isTooDeep: parser.isTooDeep,
                       comments: parser.comments, substitutions: parser.substitutions)
    }

    /// The line as the offsets count it.
    static func characters(of line: String) -> [Character] { Array(line.replacingOccurrences(of: "\r\n", with: "\n")) }

    private init(_ line: String, base: Int?) { (text, self.base) = (Self.characters(of: line), base) }

    /// A stretch of this text, counted from the start of the line.
    private func span(_ start: Int, _ end: Int) -> Range<Int> {
        let end = min(end, text.count)
        guard let base, start <= end else { return 0..<0 }
        return (base + start)..<(base + end)
    }

    private func peek(_ ahead: Int = 0) -> Character? { index + ahead < text.count ? text[index + ahead] : nil }

    private mutating func run(depth: Int) {
        while let character = peek() {
            if inWord { wordEnd = index } else { wordStart = index }
            switch character {
            case "'": index += 1; singleQuoted()
            case "\"": index += 1; doubleQuoted(depth: depth)
            case "\\": escaped()
            case "`", "$": substitution(depth: depth)
            // In `[[ $line =~ ^(#|$) ]]` it is a character like any other.
            case "#" where !inWord && !inTest:
                while let next = peek(), next != "\n" { index += 1 }
                comments.append(span(wordStart, index))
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
        wordEnd = text.count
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
        let start = index
        if peek() == "`" {
            index += 1
            var inner = ""
            while let next = peek(), next != "`" {
                if next == "\\", let after = peek(1) { inner.append(after); index += 2 } else { inner.append(next); index += 1 }
            }
            close()
            substitutions.append(span(start, index))
            // Its backslashes are gone, so nothing in it has a known place.
            nest(inner, depth: depth, at: nil)
        } else if peek(1) == "(" {
            index += 2
            let inner = untilClosingParen(isArithmetic: peek() == "(")
            // `$((n + 1))` only counts.
            if inner.hasPrefix("("), inner.hasSuffix(")"), !inner.contains(where: { "$`;\n".contains($0) }) { word += "$(…)"; inWord = true; return }
            substitutions.append(span(start, index))
            nest(inner, depth: depth, at: start + 2)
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
        brackets += 1
        defer { brackets -= 1 }
        guard brackets < Self.bracketLimit else { giveUp(); return }
        while let next = peek(), next != "}" {
            if next == "$" || next == "`" { substitution(depth: depth, inQuotes: true) } else if next == "\\" { escaped() } else { append(next); index += 1 }
        }
        if peek() != nil { append("}") }
        close()
    }

    /// Too many brackets inside brackets to follow, or to have been typed.
    private mutating func giveUp() {
        (isBroken, isTooDeep) = (true, true)
        index = text.count
    }

    /// `(( n = 1 << 2 ))` counts; it opens no heredoc and runs nothing.
    private mutating func skipArithmetic() -> Bool {
        // Each try reads to the end, so `((((…` gets only a few.
        arithmeticTries += 1
        guard arithmeticTries <= 20 else { return false }
        let start = index
        index += 1
        if skipToClosingParen(isArithmetic: true), text[index - 2] == ")", !text[start..<index].contains(where: { "`;\n".contains($0) }),
           !zip(text[start..<index], text[(start + 1)..<index]).contains(where: { $0 == "$" && $1 == "(" }) { return true }
        index = start
        return false
    }

    /// `isPiped`: `tee >(bash)` feeds what it runs.
    private mutating func nest(_ inner: String, depth: Int, at start: Int?, isPiped: Bool = false) {
        let place = start.flatMap { start in base.map { $0 + start } }
        var read = Self.read(inner, depth: depth + 1, base: place)
        for index in read.commands.indices { read.commands[index].isNested = true }
        if isPiped, !read.commands.isEmpty { read.commands[0].piped = true }
        nested += read.commands
        comments += read.comments
        substitutions += read.substitutions
        if !read.isWhole { isBroken = true }
        if read.isTooDeep { isTooDeep = true }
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
        brackets += 1
        defer { brackets -= 1 }
        guard brackets < Self.bracketLimit else { giveUp(); return false }
        var depth = 1, startsWord = true, word = "", cases = 0
        var ends: [(end: String, strip: Bool)] = []
        while let next = peek() {
            let isStart = startsWord
            startsWord = next.isWhitespace || ";&|(".contains(next)
            if startsWord || next == ")" {
                cases += word == "case" ? 1 : word == "esac" ? -1 : 0
                word = ""
            } else {
                word.append(next)
            }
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
            case ")" where depth == 1 && cases > 0: continue
            case ")":
                depth -= 1
                if depth == 0 { return true }
            default: break
            }
        }
        return false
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
            let start = index, inner = untilClosingParen()
            substitutions.append(span(start - 2, index))
            nest(inner, depth: depth, at: start, isPiped: isOutput)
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

    /// Between `[[` and `]]`.
    private var inTest = false

    private mutating func endWord() {
        guard inWord else { return }
        defer { word = ""; inWord = false; wordWasQuoted = false; target = .word }
        let place = span(wordStart, wordEnd)
        switch target {
        case .word:
            if word == "[[" { inTest = true } else if word == "]]" { inTest = false }
            current.words.append(word)
            current.spans.append(place)
        // `>&2` points at a stream, not a file.
        case .output: if !word.allSatisfy(\.isNumber), word != "-" { current.outputs.append(word); current.fileSpans.append(place) }
        case .input: if !word.allSatisfy(\.isNumber), word != "-", word != "/dev/null" { current.inputs.append(word); current.fileSpans.append(place) }
        case .hereString: (current.input, current.expandsInput, current.inputSpan) = (word, true, place)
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
        if found.count + nested.count > Self.commandLimit { index = text.count }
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
                found[heredoc.command].inputSpan = span(start, index)
            }
            // Unquoted, its `$(…)` still run.
            if !heredoc.quoted { readSubstitutions(in: input, depth: depth + 1, at: start) }
        }
        heredocs = []
    }

    private mutating func readSubstitutions(in body: String, depth: Int, at start: Int) {
        guard depth < Self.depthLimit else { giveUp(); return }
        var parser = ShellCommands(body, base: base.map { $0 + start })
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
        comments += parser.comments
        substitutions += parser.substitutions
        if parser.isBroken { isBroken = true }
        if parser.isTooDeep { isTooDeep = true }
    }
}
