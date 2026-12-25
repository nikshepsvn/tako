// What the features live check needs besides Tako's own code: a pane on a pseudo-terminal, a look at
// every request to boat, and the program that stands in for Claude Code on the box.
import Foundation

// MARK: - A pane

/// A shell on a pseudo-terminal of its own, as a pane has one.
final class Pty: @unchecked Sendable {
    private let lock = NSLock()
    private var master: Int32 = -1
    private(set) var pid: pid_t = 0
    private var bytes = Data()
    /// How many bytes came before `bytes`.
    private var dropped = 0
    private static let kept = 200_000

    /// `folder` and `extra`: where the shell starts, and what its environment has beside this program's.
    init(columns: UInt16 = 120, rows: UInt16 = 40, folder: String? = nil, extra: [String: String] = [:]) {
        let fd = posix_openpt(O_RDWR | O_NOCTTY)
        guard fd >= 0, grantpt(fd) == 0, unlockpt(fd) == 0, let name = ptsname(fd).map({ String(cString: $0) }) else { return }
        // Held open until the shell has it: a size set while nobody has the terminal open is lost.
        let shell = open(name, O_RDWR | O_NOCTTY)
        defer { close(shell) }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(shell, TIOCSWINSZ, &size)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        // A session of its own: opening the terminal then makes it the shell's controlling one.
        posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        if let folder { posix_spawn_file_actions_addchdir_np(&actions, folder) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        environment["TERM"] = "xterm-256color"
        environment["PS1"] = "$ "
        // mosh starts in no other.
        if environment["LC_ALL"] == nil, environment["LANG"]?.contains("UTF-8") != true { environment["LANG"] = "en_US.UTF-8" }
        environment["HISTFILE"] = "/dev/null"
        environment["BASH_SILENCE_DEPRECATION_WARNING"] = "1"
        environment.merge(extra) { $1 }
        let words: [String] = ["/bin/sh", "-i"]
        var argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, "/bin/sh", &actions, &attributes, &argv, &envp) == 0 else { close(fd); return }
        master = fd
        pid = child
        Thread.detachNewThread { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                self?.take(Data(buffer[0..<count]))
            }
            waitpid(child, nil, 0)
        }
    }

    private func take(_ data: Data) {
        lock.withLock {
            bytes.append(data)
            let extra = bytes.count - Self.kept
            if extra > 0 { bytes = Data(bytes.dropFirst(extra)); dropped += extra }
        }
    }

    func write(_ text: String) {
        let fd = lock.withLock { master }
        guard fd >= 0 else { return }
        var rest = Data(text.utf8)
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            rest = Data(rest.dropFirst(count))
        }
    }

    /// How much has been shown so far, to look only at what comes after.
    var mark: Int { lock.withLock { dropped + bytes.count } }

    /// What was shown since `mark`, without the codes that colour it and move the cursor.
    func text(since mark: Int = 0) -> String {
        let shown = lock.withLock { Data(bytes.dropFirst(max(0, mark - dropped))) }
        return String(decoding: shown, as: UTF8.self)
            // tmux and mosh may go to a line by its number instead of ending the one before.
            .replacingOccurrences(of: "\u{1B}\\[[0-9;]*[Hd]", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|\u{1B}\\[[0-9;?>=]*[ -/]*[@-~]|\u{1B}[()][A-Z0-9]|\u{1B}[=>78]|\r|\u{0F}",
                                  with: "", options: .regularExpression)
    }

    /// Ends the shell or whatever took its place, and everything it started.
    func end() {
        lock.withLock {
            guard pid > 0 else { return }
            kill(-pid, SIGTERM)
            kill(-pid, SIGHUP)
            pid = 0
        }
    }
}

// MARK: - What goes to boat

/// Every request this run sends to boat passes here. It writes each new box's id down before anyone
/// else hears of it, lets no box be made that the run isn't about, and looks for the made-up
/// secrets wherever boat could keep them.
final class Wire: @unchecked Sendable {
    static let shared = Wire()

    struct Upload: Equatable {
        var box: String
        /// "shared-<hash>" for one that agents starting together use.
        var session: String
        var kind: String
    }

    private let lock = NSLock()
    /// The keys (`tako-project`) a box may be made for, and what each was made as.
    private var allowed: Set<String> = []
    private var made: [(key: String, request: String, box: String)] = []
    private var record: URL?
    private var secrets: [String] = []
    /// The agents' own, for reaching Tako: in a command's variables, which boat doesn't keep, and nowhere else.
    private var tokens: [String] = []
    private var creating = 0
    private var isClosing = false
    private var _uploads: [Upload] = []
    private var _leaks: Set<String> = []
    private var _refused: [String] = []

    var boxes: [String] { lock.withLock { made.map(\.box) } }
    var uploads: [Upload] { lock.withLock { _uploads } }
    var leaks: [String] { lock.withLock { _leaks.sorted() } }
    var refused: [String] { lock.withLock { _refused } }
    var isCreating: Bool { lock.withLock { creating > 0 } }

    func allow(_ keys: Set<String>, record: URL) { lock.withLock { allowed = keys; self.record = record } }
    func watch(secret: String) { lock.withLock { secrets.append(secret) } }
    func watch(token: String) { lock.withLock { tokens.append(token) } }
    /// From here on nothing new is started: the run only deletes and asks.
    func close() { lock.withLock { isClosing = true } }

    private static func parts(_ request: URLRequest) -> [String] {
        let all = request.url?.pathComponents ?? []
        return all.firstIndex(of: "sandboxes").map { Array(all[($0 + 1)...]) } ?? []
    }

    private static func isCreate(_ request: URLRequest) -> Bool {
        request.httpMethod == "POST" && request.url?.lastPathComponent == "sandboxes"
    }

    /// Why this request must not go out, or nil.
    fileprivate func refusal(_ request: URLRequest, _ body: [String: Any]) -> String? {
        lock.withLock {
            look(request, body)
            let parts = Self.parts(request), verb = parts.last ?? ""
            if request.httpMethod == "POST", verb == "fork" { return refuse("a copy of a box") }
            guard Self.isCreate(request) else {
                return isClosing && verb == "resume" ? refuse("starting a box while the run ends") : nil
            }
            let key = (body["labels"] as? [String: String])?["tako-project"] ?? "none"
            let id = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            if isClosing { return refuse("a new box while the run ends") }
            guard allowed.contains(key) else { return refuse("a box for \(key), which this run isn't about") }
            // The same request again returns the box that the first one made.
            guard made.allSatisfy({ $0.key != key || $0.request == id }) else { return refuse("a second box for \(key)") }
            creating += 1
            return nil
        }
    }

    private func refuse(_ what: String) -> String {
        _refused.append(what)
        return what
    }

    /// After a restart of this program: the boxes made before it, still its own to delete, and no new ones.
    func takeUp(_ boxes: [(key: String, box: String)], record: URL) {
        lock.withLock {
            made = boxes.map { ($0.key, "", $0.box) }
            self.record = record
        }
    }

    /// Everything but standard input could be kept by boat, or read by any process on the box.
    private func look(_ request: URLRequest, _ body: [String: Any]) {
        var kept = body
        kept["stdin"] = nil
        let variables = kept.removeValue(forKey: "env")
        func text(_ value: Any?) -> String {
            value.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let open = (request.url?.absoluteString ?? "") + text(kept), env = text(variables)
        if secrets.contains(where: { open.contains($0) || env.contains($0) }) { _leaks.insert("a value of .env or an old sign-in outside standard input") }
        if tokens.contains(where: open.contains) { _leaks.insert("an agent's token outside a command's variables") }
    }

    fileprivate func answered(_ request: URLRequest, _ body: [String: Any], status: Int, _ data: Data) {
        lock.withLock {
            let good = (200..<300).contains(status), parts = Self.parts(request)
            if Self.isCreate(request) {
                creating -= 1
                let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                guard good, let box = (answer?["sandbox"] as? [String: Any])?["id"] as? String, !made.contains(where: { $0.box == box }) else { return }
                write(box)
                made.append(((body["labels"] as? [String: String])?["tako-project"] ?? "", request.value(forHTTPHeaderField: "Idempotency-Key") ?? "", box))
            }
            // The first part of a parcel; more of them are the same upload.
            guard good, parts.count == 2, parts[1] == "commands", let command = body["command"] as? String, command.hasSuffix("/part.1"),
                  let range = command.range(of: #"/tako-carry/[^/"]+/[a-z]+"/part\.1$"#, options: .regularExpression) else { return }
            let fields = command[range].split(separator: "/")
            _uploads.append(Upload(box: parts[0], session: String(fields[1]), kind: String(fields[2].dropLast())))
        }
    }

    private func write(_ box: String) {
        guard let record else { return }
        let fd = open(record.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        let line = Array((box + "\n").utf8)
        _ = Darwin.write(fd, line, line.count)
        fsync(fd)
        Darwin.close(fd)
    }

    /// The session Tako's provider uses in this run.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WireProtocol.self]
        return URLSession(configuration: configuration)
    }
}

final class WireProtocol: URLProtocol, @unchecked Sendable {
    private static let outside = URLSession(configuration: .ephemeral)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var sent = request
        let data = request.httpBody ?? request.httpBodyStream.map(Self.read)
        // Setting one clears the other.
        sent.httpBody = data
        let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        if let why = Wire.shared.refusal(sent, body) {
            // Final for Tako: a limit of the account is not asked again.
            let said = Data("{\"ok\":false,\"code\":\"live_check_plan\",\"message\":\"the live check refuses \(why)\"}".utf8)
            if let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil) { finish(response, said) }
            return
        }
        let request = sent
        Self.outside.dataTask(with: request) { [self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            Wire.shared.answered(request, body, status: status, data ?? Data())
            if let response { finish(response, data ?? Data()) } else { client?.urlProtocol(self, didFailWithError: error ?? URLError(.unknown)) }
        }.resume()
    }

    private func finish(_ response: URLResponse, _ data: Data) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// Once sent, a request is heard to its end: the answer may name a box.
    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}

// MARK: - On the box

/// The program that takes Claude Code's place on the box: nobody signs in there. Tako starts it
/// exactly as it starts Claude, through its own wrapper. It keeps a conversation file where Claude
/// does, sends Claude's hooks, answers a line typed into its pane, does what `live do <what>` asks for there, and starts a web server when told to.
enum StandIn {
    static let folder = ".tako-live"
    static let ready = "LIVE_READY"
    static let heard = "LIVE_HEARD"
    /// While this is in `folder`, it ends each turn and shows a prompt, as Claude does.
    static let restsFile = "rests"

    static let program = #"""
    #!/bin/sh
    # Stands in for Claude Code in Tako's live check.
    live="$HOME/.tako-live"
    mkdir -p "$live"
    # Signed out until it is asked to sign in, and signed in on this box from then on.
    if [ "${1:-}" = auth ]; then
      [ "${2:-}" != login ] || echo "$2" >> "$live/logins"
      [ -f "$live/logins" ]
      exit
    fi
    id=""; how=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --session-id) how=new; id="${2:-}" ;;
        --resume) how=resume; id="${2:-}" ;;
      esac
      shift
    done
    [ -n "$id" ] || { echo "LIVE_FAILED no conversation id"; sleep 600; exit 1; }
    # One that never writes a turn or reaches its first hook.
    [ ! -f "$live/$id.mute" ] || { echo "LIVE_MUTE"; sleep 600; exit 1; }
    talk=$(ls "$HOME"/.claude/projects/*/"$id".jsonl 2>/dev/null | head -n 1)
    if [ -z "$talk" ]; then
      talk="$HOME/.claude/projects/$(pwd | sed 's/[^A-Za-z0-9]/-/g')/$id.jsonl"
      mkdir -p "$(dirname "$talk")"
    fi
    printf '{"type":"%s","sessionId":"%s","at":"%s"}\n' "$how" "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$talk"
    {
      echo "how=$how"
      echo "cwd=$(pwd)"
      echo "pid=$$"
      echo "token=$(printf '%s' "${CLAUDE_CODE_OAUTH_TOKEN:-}" | sha256sum | cut -c1-64)"
    } > "$live/$id.report"
    ht="$HOME/.tako/bin/ht"
    rest() {
      [ -f "$live/rests" ] || return 0
      printf '{"hook_event_name":"Stop","session_id":"%s"}' "$id" | "$ht" hook claude
      printf '❯ '
    }
    printf '{"hook_event_name":"SessionStart","session_id":"%s","source":"startup"}' "$id" | "$ht" hook claude
    printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","prompt":"live check"}' "$id" | "$ht" hook claude
    printf 'LIVE_READY %s %s\n' "$how" "$id"
    rest
    serve() {
      port=$(cat "$live/$id.serve")
      rm -f "$live/$id.serve"
      if command -v python3 >/dev/null 2>&1; then
        python3 -m http.server "$port" --bind 127.0.0.1 --directory "$live/www" >/dev/null 2>&1 &
      elif command -v node >/dev/null 2>&1; then
        node -e 'const [p,d]=process.argv.slice(1);require("http").createServer((q,s)=>require("fs").readFile(d+q.url,(e,b)=>{s.statusCode=e?404:200;s.end(b)})).listen(+p,"127.0.0.1")' "$port" "$live/www" >/dev/null 2>&1 &
      else
        echo "LIVE_FAILED neither python3 nor node on the box"
      fi
    }
    while kill -0 $$ 2>/dev/null; do [ ! -f "$live/$id.serve" ] || serve; sleep 0.5; done &
    beats() {
      n=0
      while :; do
        n=$((n + 1)); event=Stop; [ $((n % 4)) -lt 2 ] && event=UserPromptSubmit
        printf '{"hook_event_name":"%s","session_id":"%s","prompt":"beat %s"}' "$event" "$id" "$n" | "$ht" hook claude
        sleep 2
      done
    }
    # A line typed into the pane is a turn, as with Claude. Only what needs no quoting in JSON is kept.
    while IFS= read -r line; do
      line=$(printf '%s' "$line" | tr -cd 'A-Za-z0-9 ')
      [ -n "$line" ] || continue
      printf '{"type":"user","sessionId":"%s","text":"%s"}\n' "$id" "$line" >> "$talk"
      printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","prompt":"%s"}' "$id" "$line" | "$ht" hook claude
      printf 'LIVE_HEARD %s\n' "$line"
      case "$line" in
        "live do mcp")
          printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
            '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"set_status","arguments":{"text":"hello from the box"}}}' \
            '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_terminals","arguments":{}}}' \
            '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"restart_server","arguments":{"terminal":"x"}}}' | "$ht" mcp > "$live/$id.mcp" ;;
        "live do permission")
          printf '{"hook_event_name":"PermissionRequest","session_id":"%s","tool_name":"Bash","tool_input":{"command":"make deploy"}}' "$id" | "$ht" permission claude > "$live/$id.permission"
          printf '{"hook_event_name":"Stop","session_id":"%s"}' "$id" | "$ht" hook claude ;;
        "live do agy")
          printf '{"hookEventName":"PreInvocation","conversationId":"agy-1","invocationNum":0,"lastUserInput":"go"}' | "$ht" hook agy >/dev/null
          sleep 1
          printf '{"hookEventName":"Stop","conversationId":"agy-1"}' | "$ht" hook agy >/dev/null ;;
        "live do work")
          at=$(date +%s)
          echo "done $at" > tako-live/done.txt && git add tako-live/done.txt &&
            git -c user.name=Live -c user.email=live@example.invalid commit -q -m "live check: work on the box" -- tako-live/done.txt >/dev/null
          echo "more $at" >> tako-live/staged.txt && git add tako-live/staged.txt
          echo "more $at" >> tako-live/unstaged.txt
          echo "later $at" > tako-live/later.txt ;;
        "live do beats") beats & ;;
        "live do leave") exit 0 ;;
      esac
      rest
    done
    echo "LIVE_FAILED the pane's input ended"
    wait
    """#

    /// The agent's own command, with the program put where the box's `claude` is before anything runs
    /// it, so that every later start, which Tako words itself, finds it too. Tako's launcher has the
    /// command in a function, `agent`, and asks `claude` about its sign-in before calling that: the
    /// program goes in between, in front of the function.
    static func install(before command: String) -> String { "true\n}\n" + install + "agent() {\n" + command }

    /// Every `claude` on the box and whether it is this one, for the report.
    static let which = #"""
    for dir in "$HOME/.tako/bin" "$HOME/.local/bin" /usr/local/bin /usr/bin /opt/*/bin $(printf '%s' "$PATH" | tr ':' ' '); do
      at="$dir/claude"
      [ -e "$at" ] || continue
      grep -q "Stands in for Claude Code" "$at" 2>/dev/null && what=stand-in || what=other
      echo "$at -> $(readlink -f "$at"): $what, $(stat -L -c '%s bytes, %y' "$at" 2>/dev/null | cut -c1-34)"
    done | awk '!seen[$0]++'
    """#

    /// Puts it back at every path in `paths` that has another program now.
    static func restore(_ paths: [String]) -> String {
        paths.map { "[ -e \($0) ] && grep -q 'Stands in for Claude Code' \($0) || { as=; [ -w \"$(dirname \($0))\" ] || as='sudo -n'; "
            + "printf '%s' '\(Data(program.utf8).base64EncodedString())' | $as sh -c 'base64 -d > \"$1.new\" && chmod 755 \"$1.new\" && mv -f \"$1.new\" \"$1\"' sh \($0); }" }
            .joined(separator: "\n")
    }

    private static var install: String {
        #"""
        at=""
        for dir in $(printf '%s' "$PATH" | tr ':' ' '); do
          [ "$dir" = "$HOME/.tako/bin" ] && continue
          [ -x "$dir/claude" ] && { at="$dir/claude"; break; }
        done
        [ -n "$at" ] || at=/usr/local/bin/claude
        put='base64 -d > "$1.$$" && chmod 755 "$1.$$" && mv -f "$1.$$" "$1"'
        as=""
        [ -w "$(dirname "$at")" ] || as="sudo -n"
        printf '%s' '\#(Data(program.utf8).base64EncodedString())' | $as sh -c "$put" sh "$at"
        grep -q "Stands in for Claude Code" "$at" 2>/dev/null || { echo "LIVE_FAILED no stand-in at $at"; sleep 600; exit 1; }

        """#
    }
}
