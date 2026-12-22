"""What the kernel knows about a process, read without tools or root (libproc, sysctl, kqueue)."""
import ctypes, os, queue, select, struct, threading, time

lib = ctypes.CDLL(None, use_errno=True)


class _Rusage(ctypes.Structure):  # struct rusage_info_v4
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in (
        "user system pkg_idle_wakeups interrupt_wakeups pageins wired resident footprint start exit "
        "child_user child_system child_pkg child_interrupt child_pageins child_elapsed disk_read disk_written "
        "q0 q1 q2 q3 q4 q5 q6 billed serviced logical_writes max_footprint instructions cycles "
        "billed_energy serviced_energy interval_max_footprint runnable").split()]


class _Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


_timebase = _Timebase()
lib.mach_timebase_info(ctypes.byref(_timebase))
_TICK = _timebase.numer / _timebase.denom / 1e9  # rusage times are in mach ticks


def usage(pid):
    """CPU seconds of the process and of the children it has reaped (with theirs), wakeups, and the
    instructions and cycles it ran (0 where the machine doesn't count them)."""
    raw = _Rusage()
    if lib.proc_pid_rusage(pid, 4, ctypes.byref(raw)) != 0:
        raise ProcessLookupError(pid)
    return {"cpu": (raw.user + raw.system) * _TICK, "child_cpu": (raw.child_user + raw.child_system) * _TICK,
            "instructions": raw.instructions, "cycles": raw.cycles, "wakeups": raw.interrupt_wakeups, "footprint": raw.footprint, "at": time.monotonic()}


def children(pid):
    buffer = (ctypes.c_int * 2048)()
    count = lib.proc_listchildpids(pid, buffer, ctypes.sizeof(buffer))
    return list(buffer[:max(0, min(count, 2048))])


def descendants(pid):
    found, stack = [], children(pid)
    while stack:
        child = stack.pop()
        found.append(child)
        stack.extend(children(child))
    return found


def path(pid):
    buffer = ctypes.create_string_buffer(4096)
    return buffer.value.decode() if lib.proc_pidpath(pid, buffer, 4096) > 0 else ""


def with_path(executable):
    buffer = (ctypes.c_int * 8192)()
    count = lib.proc_listallpids(buffer, ctypes.sizeof(buffer))
    return [pid for pid in buffer[:max(0, count)] if pid and path(pid) == executable]


def start_time(pid):
    """Seconds since 1970 (struct proc_bsdinfo's pbi_start_tvsec and tvusec)."""
    buffer = ctypes.create_string_buffer(136)
    if lib.proc_pidinfo(pid, 3, ctypes.c_uint64(0), buffer, 136) != 136:
        raise ProcessLookupError(pid)
    seconds, micros = struct.unpack_from("=QQ", buffer.raw, 120)
    return seconds + micros / 1e6


def arguments(pid):
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(262144)
    buffer = ctypes.create_string_buffer(size.value)
    if lib.sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0 or size.value < 4:
        return []
    argc = struct.unpack_from("=i", buffer.raw)[0]
    rest = buffer.raw[4:size.value]
    executable_end = rest.find(b"\0")
    rest = rest[executable_end:].lstrip(b"\0")
    return [part.decode(errors="replace") for part in rest.split(b"\0")[:argc]]


def machine_ticks():
    """(busy, total) CPU ticks of the whole machine."""
    ticks, count = (ctypes.c_uint32 * 4)(), ctypes.c_uint32(4)
    lib.host_statistics(lib.mach_host_self(), 3, ticks, ctypes.byref(count))  # HOST_CPU_LOAD_INFO
    user, system, idle, nice = ticks
    return user + system + nice, user + system + nice + idle


def command_name(argv):
    """"git status" from git's argv without its -c and -C options; else the program's name."""
    if not argv:
        return "?"
    name = os.path.basename(argv[0])
    if name != "git":
        return name
    i = 1
    while i < len(argv) and argv[i].startswith("-"):
        i += 2 if argv[i] in ("-c", "-C") else 1
    return "git " + (argv[i] if i < len(argv) else "")


class SpawnCounter:
    """Counts the processes `pid` starts, from the kernel's fork events. What each one ran is a
    best effort: one that ends before it can be looked at counts as "?"."""

    def __init__(self, pid):
        self.pid, self.count, self.commands = pid, 0, {}
        self.own = arguments(pid)
        self.known = set(children(pid))
        self.stopping = threading.Event()
        self.queue = select.kqueue()
        self.queue.control([select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                          select.KQ_NOTE_FORK)], 0)
        # Naming waits for the new process to become its program, so it has a thread of its own:
        # events that come while the counting thread is busy would be merged into one.
        self.unnamed = queue.Queue()
        self.threads = [threading.Thread(target=self.watch, daemon=True), threading.Thread(target=self.name, daemon=True)]
        for thread in self.threads:
            thread.start()

    def watch(self):
        while not self.stopping.is_set():
            if not self.queue.control(None, 1, 0.1):
                continue
            self.count += 1
            now = set(children(self.pid))
            new, self.known = now - self.known, now
            for pid in new or [None]:
                self.unnamed.put(pid)
        self.unnamed.put("end")

    def name(self):
        while (pid := self.unnamed.get()) != "end":
            argv = arguments(pid) if pid else []
            for _ in range(20):
                if argv != self.own:
                    break
                time.sleep(0.0005)
                argv = arguments(pid)
            name = command_name(argv)
            self.commands[name] = self.commands.get(name, 0) + 1

    def stop(self):
        self.stopping.set()
        for thread in self.threads:
            thread.join()
        self.queue.close()
        return self.count


def self_test():
    """The counters against known amounts; raises when one is off, so no number is reported from it."""
    import subprocess, sys
    script = ("import os,sys,time\nsys.stdin.readline()\n"
              "for i in range(40):\n os.waitpid(os.posix_spawn('/usr/bin/true',['true'],{}),0)\n"
              "while time.process_time()<1: pass\n"
              "c=os.times(); print(time.process_time(), c[2]+c[3], flush=True)\nsys.stdin.readline()")
    child = subprocess.Popen([path(os.getpid()), "-I", "-S", "-c", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    time.sleep(0.5)
    before, spawns = usage(child.pid), SpawnCounter(child.pid)
    child.stdin.write("\n"); child.stdin.flush()
    own, kids = map(float, child.stdout.readline().split())
    after, count = usage(child.pid), spawns.stop()
    started = start_time(child.pid)
    child.stdin.write("\n"); child.stdin.flush(); child.wait()
    result = {"spawns_expected": 40, "spawns_counted": count, "spawns_named": spawns.commands, "cpu_expected": round(own, 3), "cpu_read": round(after["cpu"], 3),
              "child_cpu_expected": round(kids, 3), "child_cpu_read": round(after["child_cpu"], 3),
              "start_age_s": round(time.time() - started, 2)}
    ok = (count == 40 and abs(after["cpu"] - own) < 0.1 and abs(after["child_cpu"] - kids) < 0.05
          and 1 < result["start_age_s"] < 60 and before["footprint"] > 1e6)
    if not ok:
        raise RuntimeError(f"the kernel counters don't match known amounts: {result}")
    return result


if __name__ == "__main__":
    print(self_test())
