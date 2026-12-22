"""Stands in for Claude Code in the measuring instance (scripts/climb/measure.py): bills nothing.

Unlike scripts/soak/fake-agent.py it starts through Tako's real `claude` wrapper, starts the MCP
servers its config names (as the CLI does), rests without using any CPU, and works only between
SIGUSR1 and SIGUSR2, with every agent's work seeded by its label so both sides of a comparison
are offered the same load.
"""
import time
STARTED = time.time()
import json, os, random, signal, subprocess, sys, urllib.request, uuid

if "--settings" not in sys.argv:  # `claude --version`, `claude mcp …`: not a session
    print("0.0.0 (Claude Code stand-in)")
    sys.exit(0)

signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1, signal.SIGUSR2})
STATE = os.environ["CLIMB_STATE"]
HOME = os.environ["HT_HOME"]
HT = os.path.join(HOME, "bin", "ht")
SESSION, TOKEN, LABEL = os.environ["HT_SESSION_ID"], os.environ["HT_HOOK_TOKEN"], os.environ["HT_LABEL"]
CWD = os.getcwd()


def option(name):
    for i, arg in enumerate(sys.argv):
        if arg == name:
            return sys.argv[i + 1]
        if arg.startswith(name + "="):
            return arg[len(name) + 1:]
    return None


conversation = option("--session-id") or option("--resume") or str(uuid.uuid4())
rng = random.Random(LABEL)
with open(option("--settings")) as f:
    hooks = json.load(f)["hooks"]
http_hook = hooks["PreToolUse"][0]["hooks"][0]
WORDS = ["".join(rng.choices("abcdefghijklmnopqrstuvwxyz", k=rng.randint(2, 9))) for _ in range(400)]
LINES = [f"{rng.randint(1, 9999):>5}  " + " ".join(rng.choices(WORDS, k=rng.randint(4, 14))) for _ in range(400)]


def words(n):
    return " ".join(rng.choices(WORDS, k=n))


def blob(kb):
    lines, size = [], 0
    while size < kb * 1024:
        lines.append(rng.choice(LINES))
        size += len(lines[-1]) + 1
    return "\n".join(lines)


def body(event, fields):
    return json.dumps({"session_id": conversation, "transcript_path": "/dev/null", "cwd": CWD,
                       "hook_event_name": event, "permission_mode": "default", **fields})


def post(event, **fields):
    hook = hooks[event][0]["hooks"][0]
    if hook["type"] == "command":
        subprocess.run(hook["command"], shell=True, input=body(event, fields).encode(),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        return
    request = urllib.request.Request(hook["url"], data=body(event, fields).encode(), method="POST", headers={
        "Content-Type": "application/json", "X-HT-Session": SESSION, "Authorization": "Bearer " + TOKEN})
    try:
        urllib.request.urlopen(request, timeout=5).read()
    except Exception as error:
        with open(os.path.join(STATE, "hook-errors.txt"), "a") as f:
            f.write(f"{LABEL} {event} {error}\n")


def start_mcp_servers():
    servers = []
    with open(option("--mcp-config")) as f:
        config = json.load(f)["mcpServers"]
    for server in config.values():
        process = subprocess.Popen([server["command"], *server.get("args", [])], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        for message in ({"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                         "clientInfo": {"name": "claude-code", "version": "0"}}},
                        {"method": "notifications/initialized"}, {"id": 2, "method": "tools/list"}):
            process.stdin.write((json.dumps({"jsonrpc": "2.0", **message}) + "\n").encode())
            process.stdin.flush()
            if "id" in message:
                process.stdout.readline()
        servers.append(process)
    return servers


def statusline(turn):
    now = time.time()
    payload = {"session_id": conversation, "cwd": CWD, "model": {"display_name": "Opus"},
               "cost": {"total_cost_usd": turn * 0.13}, "context_window": {"used_percentage": (turn * 3) % 100},
               "rate_limits": {"five_hour": {"used_percentage": turn % 100, "resets_at": now + 3600},
                               "seven_day": {"used_percentage": 40, "resets_at": now + 86400}}}
    subprocess.run([HT, "statusline"], input=json.dumps(payload).encode(), stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, timeout=10)


SPINNER = "✳✶✻✽"
frame = 0


def pause(seconds, stopping=lambda: False):
    """Waits as a working Claude does: the spinner line and the title move about 8 times a second."""
    global frame
    end = time.monotonic() + seconds
    while True:
        frame += 1
        mark = SPINNER[frame % len(SPINNER)]
        sys.stdout.write(f"\033]2;{mark} {LABEL}\007\r\033[2K{mark} Working… {frame // 8}s")
        sys.stdout.flush()
        left = end - time.monotonic()
        if left <= 0 or stopping():
            break
        time.sleep(min(0.12, left))


def show(text):
    sys.stdout.write("\r\033[2K" + text + "\n")
    sys.stdout.flush()


def tool(name, tool_input, response):
    use = "toolu_" + uuid.uuid4().hex[:20]
    post("PreToolUse", tool_name=name, tool_input=tool_input, tool_use_id=use)
    pause(0.05)
    post("PostToolUse", tool_name=name, tool_input=tool_input, tool_use_id=use, tool_response=response)


def one_tool():
    kind = rng.random()
    path = os.path.join(CWD, f"src/file{rng.randint(0, 6)}.txt")
    if kind < 0.4:
        out = blob(rng.randint(1, 16))
        show(out)
        tool("Bash", {"command": rng.choice(["npm test", "ls -la", "rg TODO", "git status"]), "description": words(5)},
             {"stdout": out, "stderr": "", "interrupted": False})
    elif kind < 0.65:
        tool("Read", {"file_path": path}, {"type": "text", "file": {"filePath": path, "content": blob(rng.randint(2, 16))}})
    else:
        with open(path, "a") as f:
            f.write(blob(1) + "\n")
        tool("Edit", {"file_path": path, "old_string": words(30), "new_string": blob(1)},
             {"filePath": path, "oldString": words(30), "newString": blob(1), "structuredPatch": [{"lines": blob(2).splitlines()}]})


def turn(n, tools, stopping=lambda: False):
    post("UserPromptSubmit", prompt=f"Turn {n}: " + words(rng.randint(20, 200)))
    statusline(n)
    for _ in range(tools):
        if stopping():
            break
        one_tool()
        pause(rng.uniform(0.05, 0.3))
    post("Stop", stop_hook_active=False, last_assistant_message="Done. " + blob(rng.randint(1, 4)))
    statusline(n)
    show("Done. " + words(12))
    show("❯ ")


def real_turn(n, stopping, first):
    """A turn at the pace of a real agent: a tool call every few seconds, for a minute or two."""
    post("UserPromptSubmit", prompt=f"Turn {n}: " + words(rng.randint(20, 200)))
    for _ in range(rng.randint(1, 30) if first else rng.randint(12, 30)):
        pause(rng.uniform(1.5, 6), stopping)
        if stopping():
            break
        one_tool()
    post("Stop", stop_hook_active=False, last_assistant_message="Done. " + blob(rng.randint(1, 4)))
    statusline(n)
    show("Done. " + words(12))
    show("❯ ")


def write(folder, value):
    path = os.path.join(STATE, folder, LABEL + ".json")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        json.dump(value, f)
    os.rename(path + ".tmp", path)


servers = start_mcp_servers()
post("SessionStart", source="startup")
statusline(0)
show("✻ Welcome to the Claude Code stand-in")
show("❯ ")
turns = 0
if os.environ.get("CLIMB_SEED") == "1":  # gives the saved sessions a history to restore
    for _ in range(2):
        turns += 1
        turn(turns, 3)
write("agents", {"pid": os.getpid(), "started": STARTED, "ready": time.time(), "session": SESSION, "token": TOKEN,
                 "url": http_hook.get("url"), "conversation": conversation, "cwd": CWD})
while True:
    signal.sigwait({signal.SIGUSR1})
    stopping = lambda: signal.SIGUSR2 in signal.sigpending()
    real, first = os.path.exists(os.path.join(STATE, "real-pace")), True
    while not stopping():
        turns += 1
        if real:
            real_turn(turns, stopping, first)
        else:
            turn(turns, rng.randint(4, 12), stopping)
        first = False
        end = time.monotonic() + (rng.uniform(5, 40) if real else rng.uniform(1, 4))
        while time.monotonic() < end and not stopping():
            time.sleep(0.1)
    signal.sigwait({signal.SIGUSR2})
    write("rested", {"turns": turns})
