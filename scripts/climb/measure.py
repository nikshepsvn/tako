"""Measures one Tako.app, or two in alternation, and writes a metrics.json for each.

Run it through measure.sh, which says what each option does. Every instance is separate: its own
HT_HOME under a temporary folder, a stand-in `claude` that bills nothing (agent.py), and only
processes started here are ever signalled. Numbers come from three places: Tako's own launch
timing (events.jsonl, kind "launch-timing"), the kernel's counters for its process (proc.py), and
round trips made from here.
"""
import argparse, json, os, pathlib, random, re, shutil, signal, socket, statistics, subprocess, sys, threading, time, traceback
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import proc

HERE = pathlib.Path(__file__).resolve().parent
AGENTS, SHELLS, EXTRA = 8, 3, 4   # 8 claude + 3 shells + 1 server = 12 sessions; +4 agents = 12 at work
SESSIONS = AGENTS + SHELLS + 1
BROWSER_PORT = 9447
SERVER_PORT = 47811
BUNDLE_ID = "dev.hyperterm.app"
clean_env = {k: v for k, v in os.environ.items() if not k.startswith("HT_")}

# name: (unit, what it is). Lower is better for every one.
METRICS = {
    "launch_window_ms": ("ms", "process start to the main window visible with its contents, no saved sessions"),
    "launch_ready_ms": ("ms", "process start to the control socket answering, no saved sessions"),
    "launch_restored_window_ms": ("ms", "process start to the window visible with its contents, 12 saved sessions (a bare window shows earlier; see detail.cross_check)"),
    "launch_restored_ms": ("ms", "process start to every restored terminal running its command, 12 saved sessions"),
    "launch_agents_up_ms": ("ms", "process start to the last restored agent's CLI itself running (seen from the CLI)"),
    "launch_stall_ms": ("ms", "longest main-thread block from process start until 12 sessions are restored"),
    "launch_visible_stall_ms": ("ms", "the same, only blocks that began after the window was visible"),
    "footprint_start_mb": ("MB", "app memory footprint 3 s after an empty launch"),
    "footprint_12_sessions_mb": ("MB", "app memory footprint with 12 idle sessions"),
    "footprint_after_load_mb": ("MB", "the same instance after about a minute of 12 agents working"),
    "helpers_12_sessions_mb": ("MB", "footprint of the `ht` helpers (MCP servers) 8 idle agents keep running"),
    "idle_cpu_pct": ("% of a core", "app CPU with 12 idle sessions, in front"),
    "idle_children_cpu_pct": ("% of a core", "CPU of the short-lived programs the app ran (git, ps, …) meanwhile"),
    "idle_helpers_cpu_pct": ("% of a core", "CPU of the agents' `ht` helpers meanwhile"),
    "idle_wakeups_per_s": ("/s", "interrupt wakeups of the app with 12 idle sessions"),
    "idle_spawns_per_min": ("/min", "programs the app started with 12 idle sessions"),
    "busy_cpu_pct": ("% of a core", "app CPU with 12 agents working (hooks, tool output, spinners)"),
    "busy_children_cpu_pct": ("% of a core", "CPU of the short-lived programs the app ran meanwhile"),
    "busy_spawns_per_min": ("/min", "programs the app started with 12 agents working"),
    "main_thread_stall_max_ms": ("ms", "longest main-thread block with 12 agents working"),
    "main_thread_stall_p99_ms": ("ms", "wait of the unluckiest 1% of key presses with 12 agents working"),
    "main_thread_busy_pct": ("%", "share of time the main thread was busy (blocks of 0.5 ms and up) with 12 agents working"),
    "ht_idle_p50_ms": ("ms", "`ht ls --json`, process start to exit, 12 idle sessions"),
    "ht_idle_p95_ms": ("ms", "the same, 95th percentile"),
    "ht_busy_p50_ms": ("ms", "`ht ls --json` with 12 agents working"),
    "ht_busy_p95_ms": ("ms", "the same, 95th percentile"),
    "hook_idle_p50_ms": ("ms", "PreToolUse hook as Claude sends it (HTTP), 12 idle sessions"),
    "hook_idle_p95_ms": ("ms", "the same, 95th percentile"),
    "hook_busy_p50_ms": ("ms", "PreToolUse hook with 12 agents working"),
    "hook_busy_p95_ms": ("ms", "the same, 95th percentile"),
    "bundle_mb": ("MB", "size of Tako.app"),
    "app_binary_mb": ("MB", "size of the main executable"),
    "mcp_agent_bytes": ("bytes", "`ht mcp` instructions and tools an agent is given (tokens: about bytes/4)"),
    "mcp_agent_loaded_bytes": ("bytes", "of those, the instructions and the tools marked to load at once"),
    "mcp_sumi_bytes": ("bytes", "`ht mcp` instructions and tools Sumi is given"),
    "mcp_browser_bytes": ("bytes", "`ht browser-mcp` instructions and tools"),
}
# After the compressed load, the same 12 agents at the pace of real ones (agent.py, real_turn).
METRICS.update({
    "real_cpu_pct": ("% of a core", "app CPU with 12 agents at a real pace: a tool call every few seconds, a turn every minute or two"),
    "real_children_cpu_pct": ("% of a core", "CPU of the short-lived programs the app ran meanwhile"),
    "real_main_busy_pct": ("%", "share of that time the main thread was busy in stretches over 0.5 ms"),
    "real_main_stall_p99_ms": ("ms", "how long a key press waits for the main thread then, 99th percentile"),
    "real_ginstr_per_s": ("G/s", "instructions the app ran a second then: its work, whatever the clock speed"),
    "busy_ginstr_per_s": ("G/s", "the same with 12 agents working"),
    "even_cpu_pct": ("% of a core", "app CPU with 12 agents working while other programs keep half the cores busy, the same for both sides"),
    "even_children_cpu_pct": ("% of a core", "CPU of the short-lived programs the app ran meanwhile"),
    "even_main_busy_pct": ("%", "share of that time the main thread was busy in stretches over 0.5 ms"),
    "even_main_stall_p99_ms": ("ms", "how long a key press waits for the main thread then, 99th percentile"),
    "even_ht_p50_ms": ("ms", "`ht ls --json` then"),
    "even_ht_p95_ms": ("ms", "the same, 95th percentile"),
})
# Not worth comparing on their own; they say whether two sides were offered the same conditions.
CONTEXT = {"busy_hooks_per_s", "machine_busy_idle_pct", "machine_busy_load_pct", "launch_main_ms",
           "launch_did_finish_ms", "launch_restored_shells_ms", "launch_restored_sessions_ms", "real_hooks_per_s", "even_hooks_per_s",
           "busy_clock_ghz", "even_clock_ghz", "real_clock_ghz"}


def log(text):
    print(f"[{time.strftime('%H:%M:%S')}] {text}", flush=True)


def wait_for(what, timeout, check, every=0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(every)
    raise TimeoutError(f"{what}: not within {timeout} s")


def percentile(values, q):
    ordered = sorted(values)
    position = (len(ordered) - 1) * q
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


class Side:
    """One app and everything measured about it."""

    def __init__(self, name, app):
        self.name, self.app = name, pathlib.Path(app).resolve()
        self.exe = str(self.app / "Contents/MacOS/Tako")
        self.ht = str(self.app / "Contents/Resources/bin/ht")
        self.samples, self.detail, self.problems = {}, {}, {}

    def add(self, metric, value):
        assert metric in METRICS or metric in CONTEXT, metric
        self.samples.setdefault(metric, []).append(round(value, 3))

    def note(self, name, value):
        self.detail.setdefault(name, []).append(value)

    def failed(self, what, error):
        log(f"{self.name}: {what} FAILED: {error}")
        self.problems.setdefault(what, []).append(str(error))


class Bench:
    def __init__(self, work, out):
        self.work, self.out = pathlib.Path(work), pathlib.Path(out)
        self.home, self.repos, self.state = self.work / "home", self.work / "repos", self.work / "state"
        self.seed = self.work / "seed"
        self.python = proc.path(os.getpid())  # the interpreter itself, not a stub that starts it
        (self.work / "zdot").mkdir(parents=True)
        (self.work / "bin").mkdir()
        (self.work / "zdot/.zshrc").write_text(f"export PATH=\"{self.work}/bin:$PATH\"\nPS1='%~ %# '\nunset HISTFILE\n")
        # Not http.server: its name lookup makes macOS ask about the local network, over the window.
        (self.work / "server.py").write_text(f"import socket\ns = socket.create_server(('127.0.0.1', {SERVER_PORT}))\n"
                                             "print('listening', flush=True)\nwhile True:\n    s.accept()[0].close()\n")
        claude = self.work / "bin/claude"
        claude.write_text(f"#!/bin/bash\n# argv[0] is how Tako recognises the CLI.\nexec -a claude '{self.python}' -I -S '{HERE}/agent.py' \"$@\"\n")
        claude.chmod(0o755)

    # --- one instance -------------------------------------------------------------------------

    def launch(self, side, saved, seed_run=False, external=False):
        """Starts `side` on a fresh copy of the saved data (or none) and waits for its launch timing."""
        if proc.with_path(side.exe):
            raise RuntimeError(f"{side.exe} is already running")
        for folder in (self.home, self.repos, self.state):
            shutil.rmtree(folder, ignore_errors=True)
        self.state.mkdir()
        if saved:
            shutil.copytree(self.seed / "home", self.home, symlinks=True)
            shutil.copytree(self.seed / "repos", self.repos, symlinks=True)
        else:
            self.home.mkdir()
        reset_preferences()
        run = Instance(self, side)
        env = {"HT_HOME": self.home, "ZDOTDIR": self.work / "zdot", "CLIMB_STATE": self.state,
               "TAKO_MAIN_PROBE": self.state / "main.txt", "CLIMB_SEED": "1" if seed_run else "0"}
        # Grid shows every agent at once, the most a window has to draw. ApplePersistenceIgnoreState:
        # instances here end by SIGKILL, after which macOS would ask about reopening windows.
        arguments = ["-layout", "grid", "-browserPort", str(BROWSER_PORT), "-ApplePersistenceIgnoreState", "YES"]
        opened = time.time()
        open_app(side.app, env, arguments)
        try:
            run.pid = wait_for("Tako process", 20, lambda: next(iter(proc.with_path(side.exe)), None), 0.002)
            run.started = proc.start_time(run.pid)
            if external:
                self.watch_from_outside(run)
            run.timing = wait_for("launch timing", 75, run.read_timing, 0.1)
        except Exception:
            run.stop()
            raise
        run.timing["open_to_process_ms"] = round((run.started - opened) * 1000)
        return run

    def watch_from_outside(self, run):
        """The same launch steps seen without Tako's help, to check its own timing against."""
        request = b'{"cmd":"list"}\n'
        watcher = os.environ.get("CLIMB_WINDOW_WATCHER")
        window = subprocess.Popen([watcher, str(run.pid), "30"], stdout=subprocess.PIPE, text=True) if watcher else None

        def answers():
            try:
                return control(self.home / "control.sock", request, 10)
            except OSError:
                return None
        wait_for("control socket", 30, answers, 0.003)
        run.outside["socket_ms"] = round((time.time() - run.started) * 1000)
        if window:
            line = window.communicate(timeout=40)[0].strip()
            run.outside["window_ms"] = round((float(line) - run.started) * 1000) if line else None

    # --- the saved data every restored launch starts from ----------------------------------------

    def make_seed(self, side):
        log(f"making the saved sessions with {side.name}")
        run = self.launch(side, saved=False, seed_run=True)
        try:
            for i in range(1, AGENTS + 1):
                run.check_ht("new", "claude", f"@a{i}", "--cwd", self.repo(f"a{i}"))
            for i in range(1, SHELLS + 1):
                run.check_ht("new", "shell", f"@s{i}", "--cwd", str(self.repos))
            run.check_ht("new", "server", "@web", "--cwd", str(self.repos), "--",
                         f"'{self.python}' -I -S '{self.work}/server.py'")
            run.wait_agents([f"a{i}" for i in range(1, AGENTS + 1)], 90)
            run.wait_at_rest(SESSIONS)
            time.sleep(8)  # checkpoints and the debounced sessions.json land
            if not run.quit():
                raise RuntimeError("the seeding instance didn't quit")
        except Exception:
            self.screenshot("seed-failed")
            run.stop()
            raise
        saved = json.loads((self.home / "sessions.json").read_text())
        if len(saved) != SESSIONS:
            raise RuntimeError(f"sessions.json holds {len(saved)} sessions, not {SESSIONS}")
        for name in ("events.jsonl", "hooks.log", "control.sock"):
            (self.home / name).unlink(missing_ok=True)
        shutil.rmtree(self.seed, ignore_errors=True)
        self.seed.mkdir()
        shutil.move(self.home, self.seed / "home")
        shutil.move(self.repos, self.seed / "repos")

    def repo(self, name):
        folder = self.repos / name
        if not folder.exists():
            (folder / "src").mkdir(parents=True)
            rng = random.Random(name)
            for i in range(7):
                (folder / f"src/file{i}.txt").write_text("\n".join("%030x" % rng.getrandbits(120) for _ in range(900)) + "\n")
            git = ["git", "-C", str(folder), "-c", "user.name=climb", "-c", "user.email=climb@localhost"]
            for step in (["init", "-q"], ["add", "-A"], ["commit", "-qm", "init"]):
                subprocess.run(git + step, check=True, env=clean_env)
        return str(folder)

    def screenshot(self, name):
        subprocess.run(["screencapture", "-x", str(self.out / f"{name}.png")], stderr=subprocess.DEVNULL, check=False)


class Instance:
    def __init__(self, bench, side):
        self.bench, self.side = bench, side
        self.pid, self.started, self.timing, self.outside = None, None, None, {}

    # --- talking to it ----------------------------------------------------------------------------

    def ht(self, *args, extra=None, **options):
        env = {**clean_env, "HT_HOME": str(self.bench.home), **(extra or {})}
        return subprocess.run([self.side.ht, *args], env=env, capture_output=True, text=True, timeout=30, **options)

    def check_ht(self, *args):
        result = self.ht(*args)
        if result.returncode != 0:
            raise RuntimeError(f"ht {' '.join(args[:3])}: {result.stderr.strip() or result.stdout.strip()}")
        return result.stdout

    def sessions(self):
        return json.loads(self.check_ht("ls", "--json"))

    def at_rest(self, count):
        sessions = self.sessions()
        resting = all(s["state"] in ("idle", "running") and not s.get("asleep") for s in sessions)
        return sessions if len(sessions) == count and resting else None

    def wait_at_rest(self, count, timeout=30):
        try:
            wait_for("sessions at rest", timeout, lambda: self.at_rest(count), 0.5)
        except TimeoutError as error:
            states = " ".join(f"{s['label']}={s['state']}{':' + s['stateDetail'] if s.get('stateDetail') else ''}" for s in self.sessions())
            raise TimeoutError(f"{error}; {states}") from None

    def read_timing(self):
        try:
            lines = (self.bench.home / "events.jsonl").read_text().splitlines()
        except FileNotFoundError:
            return None
        for line in lines:
            event = json.loads(line)
            if event.get("kind") == "launch-timing" and event.get("pid") == self.pid:
                return event
        return None

    def agents(self):
        found = {}
        for file in (self.bench.state / "agents").glob("*.json"):
            found[file.stem] = json.loads(file.read_text())
        return found

    def wait_agents(self, labels, timeout):
        return wait_for(f"{len(labels)} agents ready", timeout,
                        lambda: (lambda up: up if set(labels) <= set(up) else None)(self.agents()), 0.1)

    def signal_agents(self, sig):
        for agent in self.agents().values():
            os.kill(agent["pid"], sig)

    def sample(self, name, seconds):
        """Every thread's stacks, once a millisecond. It slows Tako down, so nothing is measured meanwhile."""
        out = self.bench.out / f"{self.side.name}-{name}.sample.txt"
        subprocess.run(["sudo", "-n", "/usr/bin/sample", str(self.pid), str(seconds), "1", "-mayDie", "-file", str(out)],
                       capture_output=True, check=False)
        subprocess.run(["sudo", "-n", "chmod", "644", str(out)], capture_output=True, check=False)
        if not out.exists():
            raise RuntimeError("sample wrote nothing")

    # --- ending it -----------------------------------------------------------------------------------

    def quit(self):
        """As ⌘Q would, so everything is saved."""
        quit_app(self.pid)
        try:
            wait_for("quit", 20, lambda: not alive(self.pid), 0.05)
            return True
        except TimeoutError:
            return False

    def stop(self):
        """SIGKILL, with everything it started: the next launch begins from a copy, not from this."""
        for pid in ([self.pid] if self.pid else proc.with_path(self.side.exe)):
            family = proc.descendants(pid)
            for each in [pid] + family:
                try:
                    os.kill(each, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass  # `login` is root's; it goes when its shell does
            try:
                wait_for("processes gone", 10, lambda: not any(alive(p) for p in [pid] + family))
            except TimeoutError as error:
                log(f"after stopping {self.side.name}: {error}")

    # --- measuring -----------------------------------------------------------------------------------

    def helpers(self):
        return [pid for pid in proc.descendants(self.pid) if os.path.basename(proc.path(pid)) == "ht"]

    def footprint_mb(self):
        return proc.usage(self.pid)["footprint"] / 1e6

    def main_blocks(self, start, end):
        """(start, ms) of each stretch the main thread was busy, between two times (s since 1970)."""
        blocks = []
        for line in (self.bench.state / "main.txt").read_text().splitlines():
            begin, length = map(int, line.split())
            if start <= begin / 1e6 <= end:
                blocks.append((begin / 1e6, length / 1000))
        return blocks

    def window(self, seconds):
        """Counters over the next `seconds`."""
        helpers = {pid: proc.usage(pid) for pid in self.helpers()}
        hooks = self.hook_lines()
        spawns = proc.SpawnCounter(self.pid)
        busy0, total0 = proc.machine_ticks()
        before, start = proc.usage(self.pid), time.time()
        time.sleep(seconds)
        after, end = proc.usage(self.pid), time.time()
        busy1, total1 = proc.machine_ticks()
        count = spawns.stop()
        length = after["at"] - before["at"]
        helper_cpu = 0
        for pid, was in helpers.items():
            try:
                helper_cpu += proc.usage(pid)["cpu"] - was["cpu"]
            except ProcessLookupError:
                pass
        return {"start": start, "end": end, "seconds": length,
                "cpu_pct": 100 * (after["cpu"] - before["cpu"]) / length,
                "children_cpu_pct": 100 * (after["child_cpu"] - before["child_cpu"]) / length,
                # The same work takes more CPU time on a core that runs slower, which a less busy machine does.
                "ginstr_per_s": (after["instructions"] - before["instructions"]) / 1e9 / length,
                "clock_ghz": (after["cycles"] - before["cycles"]) / 1e9 / max(1e-9, after["cpu"] - before["cpu"]),
                "helpers_cpu_pct": 100 * helper_cpu / length,
                "wakeups_per_s": (after["wakeups"] - before["wakeups"]) / length,
                "spawns_per_min": 60 * count / length, "spawned": dict(sorted(spawns.commands.items(), key=lambda x: -x[1])),
                "machine_busy_pct": 100 * (busy1 - busy0) / max(1, total1 - total0),
                "hooks_per_s": (self.hook_lines() - hooks) / length}

    def hook_lines(self):
        return sum(len(p.read_bytes().splitlines()) for p in self.bench.home.glob("hooks*.log"))

    def probe_ht(self, count):
        env = {**clean_env, "HT_HOME": str(self.bench.home)}
        rng, times = random.Random(1), []
        with open(os.devnull, "w") as null:
            for _ in range(count):
                time.sleep(rng.uniform(0.01, 0.04))
                began = time.perf_counter()
                pid = os.posix_spawn(self.side.ht, ["ht", "ls", "--json"], env,
                                     file_actions=[(os.POSIX_SPAWN_DUP2, null.fileno(), 1)])
                status = os.waitpid(pid, 0)[1]
                times.append((time.perf_counter() - began) * 1000)
                if status != 0:
                    raise RuntimeError(f"ht ls failed: {status}")
        return times

    def probe_hook(self, count):
        """One connection per event, the body and headers claude-settings.json describes."""
        agent = self.agents()["a1"]
        if not agent["url"]:
            raise RuntimeError("claude-settings.json sends no HTTP hooks")
        host, port, route = re.match(r"http://([^:/]+):(\d+)(/.*)", agent["url"]).groups()
        rng, times = random.Random(2), []

        def send(event, **fields):
            body = json.dumps({"session_id": agent["conversation"], "transcript_path": "/dev/null", "cwd": agent["cwd"],
                               "hook_event_name": event, "permission_mode": "default", **fields}).encode()
            head = (f"POST {route} HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: application/json\r\nX-HT-Session: {agent['session']}\r\n"
                    f"Authorization: Bearer {agent['token']}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n").encode()
            began = time.perf_counter()
            with socket.create_connection((host, int(port)), timeout=10) as connection:
                connection.sendall(head + body)
                reply = b""
                while chunk := connection.recv(65536):
                    reply += chunk
            took = (time.perf_counter() - began) * 1000
            if b" 200 " not in reply.split(b"\r\n", 1)[0]:
                raise RuntimeError(f"hook answered {reply[:60]!r}")
            return took
        for i in range(count):
            time.sleep(rng.uniform(0.005, 0.03))
            times.append(send("PreToolUse", tool_name="Edit", tool_use_id=f"toolu_climb{i}", tool_input={
                "file_path": agent["cwd"] + "/src/file1.txt", "old_string": "x" * 700, "new_string": "y" * 1000}))
        send("Stop", stop_hook_active=False, last_assistant_message="Done.")
        return times


def open_app(app, env, arguments):
    command = ["open", "-n"]
    for key, value in env.items():
        command += ["--env", f"{key}={value}"]
    subprocess.run(command + [str(app), "--args", *arguments], check=True, env=clean_env)


def quit_app(pid):
    subprocess.run(["osascript", "-l", "JavaScript", "-e", "ObjC.import('AppKit'); $.NSRunningApplication"
                    f".runningApplicationWithProcessIdentifier({pid}).terminate"], capture_output=True, check=False)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def control(path, request, timeout):
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(timeout)
        connection.connect(str(path))
        connection.sendall(request)
        reply = b""
        while not reply.endswith(b"\n"):
            chunk = connection.recv(65536)
            if not chunk:
                break
            reply += chunk
    return reply


def reset_preferences():
    """Each launch starts from default preferences. Only on CI: these are the installed app's too."""
    if os.environ.get("CI") == "true":
        subprocess.run(["defaults", "delete", BUNDLE_ID], capture_output=True, check=False)


def press_wait(blocks, seconds, q):
    """How long a key pressed at a random moment waits for the main thread, at quantile q, in ms:
    pressed while a block of d ms has r ms left, it waits r."""
    lengths = [length for _, length in blocks]
    total = seconds * 1000

    def share_above(wait):
        return sum(length - wait for length in lengths if length > wait) / total
    if share_above(0) <= 1 - q:
        return 0.0
    low, high = 0.0, max(lengths)
    for _ in range(50):
        middle = (low + high) / 2
        low, high = (middle, high) if share_above(middle) > 1 - q else (low, middle)
    return high


# --- phases -------------------------------------------------------------------------------------------

def record_launch(side, run, saved):
    timing = run.timing
    needed = ["window_ms", "socket_ms"] + (["restored_ms"] if saved else [])
    missing = [name for name in needed if name not in timing]
    side.note("launches", {"saved": saved, **{k: v for k, v in timing.items() if k not in ("t", "kind", "text")}})
    if saved and (timing["terminals"], timing["commands"]) != (SESSIONS, AGENTS + 1):
        raise RuntimeError(f"restored {timing['terminals']} terminals and {timing['commands']} commands")
    if saved:
        up = run.wait_agents([f"a{i}" for i in range(1, AGENTS + 1)], 60)
        agents_up = (max(agent["started"] for agent in up.values()) - run.started) * 1000
    if missing:
        raise RuntimeError(f"launch timing has no {', '.join(missing)}: {timing}")
    if not saved:
        side.add("launch_window_ms", timing["window_ms"])
        side.add("launch_ready_ms", timing["socket_ms"])
        side.add("launch_main_ms", timing["main_ms"])
        side.add("launch_did_finish_ms", timing["did_finish_ms"])
        return
    side.add("launch_restored_window_ms", timing["window_ms"])
    side.add("launch_restored_ms", timing["restored_ms"])
    side.add("launch_restored_shells_ms", timing["terminals_ms"])
    side.add("launch_restored_sessions_ms", timing["restore_ms"])
    side.add("launch_agents_up_ms", agents_up)
    time.sleep(1.5)  # the probe writes about once a second
    blocks = run.main_blocks(run.started, run.started + timing["restored_ms"] / 1000)
    side.add("launch_stall_ms", max((length for _, length in blocks), default=0))
    shown = run.started + timing["window_ms"] / 1000
    side.add("launch_visible_stall_ms", max((length for start, length in blocks if start >= shown), default=0))


def launches(bench, sides, count):
    if count == 0:
        return
    for saved in (False, True):
        kind = "restored" if saved else "empty"
        for side in sides:  # not counted: the first run after a build reads the bundle from disk
            run = bench.launch(side, saved, external=True)
            side.note("cross_check", {"saved": saved, "tako": run.timing, "outside": run.outside})
            log(f"{side.name} {kind} warm-up: tako says {run.timing}, seen from outside {run.outside}")
            if side is sides[0]:
                time.sleep(3)
                bench.screenshot(f"{kind}-launch")
            run.stop()
        for i in range(count):
            for side in (sides if i % 2 == 0 else sides[::-1]):
                try:
                    run = bench.launch(side, saved)
                except Exception as error:
                    side.failed(f"{kind} launch", error)
                    continue
                try:
                    record_launch(side, run, saved)
                    if not saved:
                        time.sleep(3)
                        side.add("footprint_start_mb", run.footprint_mb())
                except Exception as error:
                    side.failed(f"{kind} launch", error)
                run.stop()
        log(f"{kind} launches: " + "; ".join(f"{s.name} {s.samples.get('launch_restored_ms' if saved else 'launch_window_ms')}" for s in sides))


def add_latency(side, name, times):
    side.add(f"{name}_p50_ms", percentile(times, 0.5))
    side.add(f"{name}_p95_ms", percentile(times, 0.95))
    side.note(f"{name}_ms", [round(t, 2) for t in times])


def steady(bench, side, index, options):
    """One instance: idle with 12 sessions, then 12 agents at work, then at rest again."""
    run = bench.launch(side, saved=True)
    try:
        record_launch(side, run, saved=True)
        run.wait_at_rest(SESSIONS)
        time.sleep(max(0, run.started + 15 - time.time()))
        idle = run.window(options.idle)
        if not run.at_rest(SESSIONS):
            raise RuntimeError("a session stopped resting during the idle window")
        side.add("idle_cpu_pct", idle["cpu_pct"])
        side.add("idle_children_cpu_pct", idle["children_cpu_pct"])
        side.add("idle_helpers_cpu_pct", idle["helpers_cpu_pct"])
        side.add("idle_wakeups_per_s", idle["wakeups_per_s"])
        side.add("idle_spawns_per_min", idle["spawns_per_min"])
        side.add("machine_busy_idle_pct", idle["machine_busy_pct"])
        side.add("footprint_12_sessions_mb", run.footprint_mb())
        helpers = run.helpers()
        if helpers:
            side.add("helpers_12_sessions_mb", sum(proc.usage(pid)["footprint"] for pid in helpers) / 1e6)
        side.note("idle_windows", {**idle, "front": front_app(), "helpers": len(helpers)})
        add_latency(side, "ht_idle", run.probe_ht(options.probes))
        add_latency(side, "hook_idle", run.probe_hook(options.probes))

        for i in range(1, EXTRA + 1):
            run.check_ht("new", "claude", f"@b{i}", "--cwd", bench.repo(f"b{i}"))
        run.wait_agents([f"a{i}" for i in range(1, AGENTS + 1)] + [f"b{i}" for i in range(1, EXTRA + 1)], 60)
        run.signal_agents(signal.SIGUSR1)
        time.sleep(6)
        busy = run.window(options.busy)
        if index == 0:
            bench.screenshot(f"{side.name}-busy")
        states = [s["state"] for s in run.sessions() if s["kind"] == "claude"]
        side.add("busy_cpu_pct", busy["cpu_pct"])
        side.add("busy_children_cpu_pct", busy["children_cpu_pct"])
        side.add("busy_spawns_per_min", busy["spawns_per_min"])
        side.add("busy_hooks_per_s", busy["hooks_per_s"])
        side.add("machine_busy_load_pct", busy["machine_busy_pct"])
        add_latency(side, "ht_busy", run.probe_ht(options.probes))
        add_latency(side, "hook_busy", run.probe_hook(options.probes))
        side.note("busy_windows", {**busy, "front": front_app(), "agent_states": states})
        blocks = run.main_blocks(busy["start"], busy["end"])
        side.add("main_thread_stall_max_ms", max((length for _, length in blocks), default=0))
        side.add("main_thread_stall_p99_ms", press_wait(blocks, busy["seconds"], 0.99))
        side.add("main_thread_busy_pct", 100 * sum(length for _, length in blocks) / 1000 / busy["seconds"])
        side.note("longest_blocks_ms", sorted((round(length, 1) for _, length in blocks), reverse=True)[:20])
        if busy["ginstr_per_s"]:
            side.add("busy_ginstr_per_s", busy["ginstr_per_s"])
            side.add("busy_clock_ghz", busy["clock_ghz"])
        if options.even:
            even_load(side, run, options)
        if options.sample:
            run.sample(f"busy-{index}", options.sample)
        run.signal_agents(signal.SIGUSR2)
        wait_for("agents at rest", 30, lambda: len(list((bench.state / "rested").glob("*.json"))) == AGENTS + EXTRA, 0.2)
        time.sleep(5)
        side.add("footprint_after_load_mb", run.footprint_mb())
        if options.real:
            real_pace(bench, side, run, index, options)
        errors = bench.state / "hook-errors.txt"
        if errors.exists():
            side.note("hook_errors", errors.read_text().splitlines()[:20])
        if index == 0:
            try:
                mcp_sizes(bench, side, run)
            except Exception as error:
                side.failed("mcp sizes", error)
        if options.late_idle and index == 0:
            time.sleep(max(0, run.started + 130 + options.busy - time.time()))
            side.note("late_idle_window", {**run.window(options.idle), "note": "12 agents, 3 shells, 1 server, over two minutes after launch"})
    finally:
        for name in ("events.jsonl",):
            if (bench.home / name).exists():
                shutil.copy(bench.home / name, bench.out / f"{side.name}-{index}-{name}")
        run.stop()


def even_load(side, run, options):
    """The busy window again with half the cores kept spinning by something else, the same for both
    sides: a side whose own children do less leaves the machine quieter, its cores then run slower,
    and its CPU time and waits would come out longer for the same work."""
    spinners = [subprocess.Popen([sys.executable, "-c", "while True: pass"]) for _ in range(max(1, (os.cpu_count() or 2) // 2))]
    try:
        time.sleep(3)
        even = run.window(options.even)
        add_latency(side, "even_ht", run.probe_ht(options.probes))
    finally:
        for spinner in spinners:
            spinner.kill()
            spinner.wait()
    blocks = run.main_blocks(even["start"], even["end"])
    side.add("even_cpu_pct", even["cpu_pct"])
    side.add("even_children_cpu_pct", even["children_cpu_pct"])
    side.add("even_main_busy_pct", 100 * sum(length for _, length in blocks) / 1000 / even["seconds"])
    side.add("even_main_stall_p99_ms", press_wait(blocks, even["seconds"], 0.99))
    side.add("even_hooks_per_s", even["hooks_per_s"])
    if even["ginstr_per_s"]:
        side.add("even_clock_ghz", even["clock_ghz"])
    side.note("even_windows", {**even, "spinners": len(spinners), "cores": os.cpu_count()})


def real_pace(bench, side, run, index, options):
    (bench.state / "real-pace").touch()
    run.signal_agents(signal.SIGUSR1)
    time.sleep(10)
    real = run.window(options.real)
    blocks = run.main_blocks(real["start"], real["end"])
    side.add("real_cpu_pct", real["cpu_pct"])
    side.add("real_children_cpu_pct", real["children_cpu_pct"])
    side.add("real_main_busy_pct", 100 * sum(length for _, length in blocks) / 1000 / real["seconds"])
    side.add("real_main_stall_p99_ms", press_wait(blocks, real["seconds"], 0.99))
    side.add("real_hooks_per_s", real["hooks_per_s"])
    if real["ginstr_per_s"]:
        side.add("real_ginstr_per_s", real["ginstr_per_s"])
        side.add("real_clock_ghz", real["clock_ghz"])
    side.note("real_windows", real)
    if options.sample:
        run.sample(f"real-{index}", options.sample)


def front_app():
    result = subprocess.run(["lsappinfo", "info", "-only", "name", "front"], capture_output=True, text=True, check=False).stdout
    if not result.strip():
        front = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, check=False).stdout.strip()
        result = subprocess.run(["lsappinfo", "info", "-only", "name", front], capture_output=True, text=True, check=False).stdout
    return result.strip()


def mcp_sizes(bench, side, run):
    """What an agent's CLI receives from Tako's MCP servers before its first turn."""
    def ask(arguments, session):
        env = {**clean_env, "HT_HOME": str(bench.home), "HT_SESSION_ID": session["id"], "HT_LABEL": session["label"]}
        # By the path Tako's mcp.json gives: the instructions repeat it, so its length counts.
        server = subprocess.Popen([str(bench.home / "bin/ht"), *arguments], env=env, cwd=session["cwd"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        replies = []
        for i, (method, params) in enumerate([("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                               "clientInfo": {"name": "climb", "version": "1"}}), ("tools/list", {})]):
            server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n")
            server.stdin.flush()
            replies.append(json.loads(server.stdout.readline())["result"])
        server.stdin.close()
        server.wait(10)
        compact = lambda value: len(json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode())
        instructions = len(replies[0].get("instructions", "").encode())
        tools = replies[1]["tools"]
        if not tools:
            raise RuntimeError(f"{arguments} listed no tools")
        loaded = [t for t in tools if (t.get("_meta") or {}).get("anthropic/alwaysLoad")]
        sizes = {t["name"]: compact(t) for t in tools}
        return {"instructions": instructions, "tools": compact(tools), "count": len(tools), "total": instructions + compact(tools),
                "loaded": instructions + sum(compact(t) for t in loaded), "loaded_tools": [t["name"] for t in loaded],
                "largest": dict(sorted(sizes.items(), key=lambda x: -x[1])[:8])}
    sessions = run.sessions()
    agent = next(s for s in sessions if s["label"] == "a1")
    normal, browser = ask(["mcp"], agent), ask(["browser-mcp", str(BROWSER_PORT)], agent)
    side.add("mcp_agent_bytes", normal["total"])
    side.add("mcp_agent_loaded_bytes", normal["loaded"])
    side.add("mcp_browser_bytes", browser["total"])
    side.note("mcp", {"agent": normal, "browser": browser})
    run.check_ht("sumi")
    sumi = wait_for("Sumi's session", 20, lambda: next((s for s in run.sessions() if s.get("organizer")), None), 0.5)
    result = ask(["mcp"], sumi)
    if result["total"] == normal["total"]:
        raise RuntimeError("Sumi got an agent's tools")
    side.add("mcp_sumi_bytes", result["total"])
    side.note("mcp", {"sumi": result})


def bundle_sizes(side):
    def size(path):
        if path.is_symlink() or path.is_file():
            return path.lstat().st_size
        return sum(p.lstat().st_size for p in path.rglob("*") if p.is_symlink() or p.is_file())
    side.add("bundle_mb", size(side.app) / 1e6)
    side.add("app_binary_mb", size(pathlib.Path(side.exe)) / 1e6)
    parts = {}
    for folder in ("MacOS", "Frameworks", "Resources", "Resources/ghostty", "Frameworks/Chromium Embedded Framework.framework/Versions/A",
                   "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources",
                   "Frameworks/Chromium Embedded Framework.framework/Versions/A/Libraries"):
        base = side.app / "Contents" / folder
        if base.is_dir():
            for entry in base.iterdir():
                parts[str(entry.relative_to(side.app / "Contents"))] = round(size(entry) / 1e6, 2)
    side.note("bundle_parts_mb", dict(sorted(parts.items(), key=lambda x: -x[1])[:25]))


# --- results --------------------------------------------------------------------------------------------

def result(side, machine, self_test, conditions):
    metrics, unavailable = {}, {}
    for name, (unit, about) in METRICS.items():
        samples = side.samples.get(name, [])
        if not samples:
            unavailable[name] = "; ".join(f"{k}: {v[0]}" for k, v in side.problems.items()) or "not measured in this run"
            continue
        metrics[name] = {"unit": unit, "about": about, "samples": samples, "median": round(statistics.median(samples), 3),
                         "spread": round(max(samples) - min(samples), 3), "min": min(samples), "max": max(samples)}
        if name.startswith("mcp_"):
            metrics[name]["tokens_estimate"] = round(metrics[name]["median"] / 4)
    context = {name: {"samples": side.samples[name], "median": round(statistics.median(side.samples[name]), 3)}
               for name in sorted(CONTEXT) if name in side.samples}
    return {"schema": 1, "side": side.name, "commit": os.environ.get(f"CLIMB_{side.name.upper()}_COMMIT", ""),
            "measured_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "machine": machine, "conditions": conditions,
            "metrics": metrics, "context": context, "unavailable": unavailable, "problems": side.problems,
            "counter_self_test": self_test, "detail": side.detail}


def machine_facts():
    def read(*command):
        return subprocess.run(command, capture_output=True, text=True, check=False).stdout.strip()
    watcher = os.environ.get("CLIMB_WINDOW_WATCHER")
    return {"model": read("sysctl", "-n", "hw.model"), "cpu": read("sysctl", "-n", "machdep.cpu.brand_string"),
            "cores": int(read("sysctl", "-n", "hw.ncpu") or 0), "memory_gb": int(read("sysctl", "-n", "hw.memsize") or 0) / 2**30,
            "macos": read("sw_vers", "-productVersion"), "virtual": read("sysctl", "-n", "kern.hv_vmm_present") == "1",
            "login_shell": read("dscl", ".", "-read", f"/Users/{os.environ.get('USER', '')}", "UserShell").split(" ")[-1],
            "display": read(watcher) if watcher else "unknown"}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("apps", nargs="+", metavar="name=Tako.app")
    parser.add_argument("--out", required=True)
    parser.add_argument("--launches", type=int, default=8)
    parser.add_argument("--rounds", type=int, default=4)
    parser.add_argument("--idle", type=float, default=60)
    parser.add_argument("--busy", type=float, default=40)
    parser.add_argument("--probes", type=int, default=120)
    parser.add_argument("--real", type=float, default=60, help="seconds at a real pace (0: skip)")
    parser.add_argument("--even", type=float, default=30, help="seconds of the busy load with half the cores spinning (0: skip)")
    parser.add_argument("--sample", type=int, default=0, help="seconds to profile Tako after each busy window (0: don't)")
    parser.add_argument("--late-idle", action="store_true")
    options = parser.parse_args()
    out = pathlib.Path(options.out)
    out.mkdir(parents=True, exist_ok=True)
    sides = [Side(*pair.split("=", 1)) for pair in options.apps]
    machine = machine_facts()
    log(f"machine: {machine}")
    if os.path.basename(machine["login_shell"]) != "zsh":
        sys.exit(f"the login shell is {machine['login_shell']}; Tako's shell integration needs zsh here (sudo chsh -s /bin/zsh)")
    self_test = proc.self_test()
    log(f"counters: {self_test}")
    conditions = {"sessions": f"{AGENTS} stand-in claude, {SHELLS} shells, 1 server", "working_agents": AGENTS + EXTRA,
                  "pace": "compressed: each agent takes a turn about every 4 s and a tool call every 0.3 s, far faster than a real one",
                  "layout": "grid", "configuration": "Release", "idle_window_s": options.idle, "busy_window_s": options.busy,
                  "real_window_s": options.real, "probes_per_round": options.probes, "launch_runs": options.launches, "steady_rounds": options.rounds,
                  "launches_are_warm": "one launch of each side runs first and isn't counted; a cold disk cache isn't measured",
                  "idle_window_starts": "15 s after launch, within the two minutes Tako watches new agents' startup screens"}
    # A short path: the control socket's must fit in 104 bytes. Resolved: Tako compares real paths.
    work = pathlib.Path(subprocess.run(["mktemp", "-d", "/private/tmp/climb.XXXXXX"], capture_output=True, text=True, check=True).stdout.strip())
    bench = Bench(work, out)
    failed = False
    try:
        for side in sides:
            bundle_sizes(side)
        bench.make_seed(sides[0])
        launches(bench, sides, options.launches)
        for index in range(options.rounds):
            for side in (sides if index % 2 == 0 else sides[::-1]):
                log(f"round {index + 1} of {options.rounds}: {side.name}")
                try:
                    steady(bench, side, index, options)
                except Exception as error:
                    traceback.print_exc()
                    bench.screenshot(f"{side.name}-{index}-failed")
                    side.failed("steady round", error)
    except Exception as error:
        traceback.print_exc()
        bench.screenshot("failed")
        failed = True
        for side in sides:
            side.failed("run", error)
    finally:
        for side in sides:
            folder = out / side.name
            folder.mkdir(exist_ok=True)
            (folder / "metrics.json").write_text(json.dumps(result(side, machine, self_test, conditions), indent=1, ensure_ascii=False) + "\n")
        shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if failed or any(side.problems for side in sides) else 0)


if __name__ == "__main__":
    main()
