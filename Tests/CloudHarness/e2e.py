# Drives a cloud pane end to end: Tako's coordinator (Live) + the pane's attach loop in a pty.
import os, pty, sys, time, select, subprocess, signal, uuid, re, json
S = os.environ['HARNESS_DIR']
scenario = sys.argv[1]            # existing | create
project = sys.argv[2]
box = os.environ.get('TAKO_TEST_BOX', '') if scenario == 'existing' else ''
if scenario == 'existing' and not box: sys.exit('set TAKO_TEST_BOX')
home = f'{S}/hthome-{scenario}'
os.makedirs(home, exist_ok=True)
sid = str(uuid.uuid4()).upper()
env = dict(os.environ, HT_HOME=home, TAKO_TEST_BOX=box)
for k in list(env):
    if k.startswith('HT_') and k != 'HT_HOME': del env[k]
if scenario == 'create': env['TAKO_CLOUD_TRANSPORT'] = 'ssh'
live_args = [f'{S}/.build/debug/Live', project, sid]
live = subprocess.Popen(live_args, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
line = live.stdout.readline().strip()
assert line.startswith('LINE '), line
cmd = line[5:]
T0 = time.time()
def log(msg): print(f'[{time.time()-T0:6.1f}s] {msg}', flush=True)
log(f'launch line: {cmd}')
pid, fd = pty.fork()
if pid == 0:
    os.environ.clear(); os.environ.update(env); os.environ['TERM'] = 'xterm-ghostty'
    os.execvp('/bin/sh', ['/bin/sh', '-c', cmd])
import fcntl, termios, struct
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 40, 120, 0, 0))
buf = ''
def clean(s): return re.sub(r'\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]|\x1b[=>]|\r', '', s)
def pump(t=0.3):
    global buf
    end = time.time() + t
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try: d = os.read(fd, 65536)
            except OSError: return False
            if not d: return False
            buf += d.decode('utf-8', 'replace')
    return True
def wait_for(pattern, timeout, since=0):
    end = time.time() + timeout
    while time.time() < end:
        if not pump(0.3): break
        m = re.search(pattern, clean(buf[since:]))
        if m: return m
    return None
def send(s): os.write(fd, s.encode())
def tako_lines(): return [l for l in clean(buf).split('\n') if '[tako]' in l]
def children(p):
    out = subprocess.run(['pgrep', '-P', str(p)], capture_output=True, text=True).stdout.split()
    return [int(x) for x in out]
def tree(p):
    res = []
    for c in children(p): res += [c] + tree(c)
    return res
def names(pids):
    return {p: os.path.basename(subprocess.run(['ps', '-o', 'comm=', '-p', str(p)], capture_output=True, text=True).stdout.strip()) for p in pids}
def ctl(name): open(f'{home}/cloud/ctl/{name}', 'w').close()
ok = True
def check(cond, what):
    global ok
    log(('PASS ' if cond else 'FAIL ') + what)
    ok = ok and bool(cond)

m = wait_for(r'TAKO_REMOTE_READY (\S+) (\d+)', 240)
check(m, 'attached and the remote command runs')
if not m:
    log('\n'.join(tako_lines()[-5:])); log(clean(buf)[-800:])
    sys.exit(1)
host, rpid = m.group(1), m.group(2)
log(f'remote host {host} pid {rpid}')
transport = names(tree(pid))
log(f'local pane processes: {sorted(set(transport.values()))}')
expected = 'ssh' if scenario == 'create' else 'mosh-client'
check(expected in transport.values(), f'pane runs over {expected}')
mark = len(buf)
send('hello\r')
check(wait_for(r'echo:hello', 20, mark), 'typed input reaches the agent and its output comes back')

# Network loss: kill the local transport; tmux keeps the agent.
victim = [p for p, n in names(tree(pid)).items() if n in ('mosh-client', 'ssh')]
log(f'killing transport {victim}')
time.sleep(21)   # past the "mosh never connected" window, so it reattaches over the same transport
mark = len(buf)
for p in victim: os.kill(p, signal.SIGKILL)
check(wait_for(r'Connection lost \(exit \d+\)\. Reattaching in 1s\.', 20, mark), 'a dropped link says so on one line')
check(wait_for(r'TAKO_REMOTE_READY \S+ ' + rpid, 90, mark), 'reattached to the same agent process (tmux kept it alive)')
mark = len(buf)
send('again\r')
check(wait_for(r'echo:again', 20, mark), 'same agent answers after the reattach')

if scenario == 'existing':
    mark = len(buf)
    time.sleep(62)          # idle setting is 1 minute in the driver
    ctl('stop')
    check(wait_for(r'box stopped after 1 idle minutes', 120, mark), 'idle stop is shown in the pane')
    check(wait_for(r'Press Return to start it again', 10, mark), 'pane offers to start the box again')
    st = subprocess.run(['sh', '-c', f'curl -sS https://boat.dev/api/v1/sandboxes/{box} -H "Authorization: Bearer $(security find-generic-password -s tako-boat-api-key -a $USER -w)"'], capture_output=True, text=True).stdout
    log('box state after stop: ' + (re.search(r'"state":"(\w+)"', st).group(1) if '"state"' in st else st[:120]))
    mark = len(buf)
    t = time.time()
    send('\r')
    m2 = wait_for(r'TAKO_REMOTE_READY (\S+) (\d+)', 400, mark)
    check(m2, f'Return resumes the box and restarts the agent session ({time.time()-t:.0f}s)')
    if m2: log(f'after resume: host {m2.group(1)} pid {m2.group(2)} (before: {rpid})')
    if not m2: log(clean(buf[mark:])[-1500:])

mark = len(buf)
send('quit\r')
check(wait_for(r'Press Return to open it again', 30, mark), 'the agent ended: the pane offers to open it again')
check(not os.path.exists(f'{home}/cloud/sessions/{sid}.attached'), 'and no longer counts as attached')
check(open(f'{home}/cloud/sessions/{sid}.pid').read().strip() == str(pid), 'the attach loop took the shell\'s place: no shell to fall back to')
os.close(fd)
_, status = os.waitpid(pid, 0)
check(not os.path.exists(f'{home}/cloud/sessions/{sid}.pid'), 'closing the pane removes the pid file')
log('pane status lines: ' + ' | '.join(l.strip() for l in tako_lines()))
if scenario == 'create':
    rec = json.load(open(f'{home}/cloud/boxes.json'))
    log(f'created box record: {rec}')
    ctl('delete')
    time.sleep(8)
live.terminate()
rest = live.stdout.read()
log('coordinator: ' + ' | '.join(l for l in rest.split('\n') if l.strip())[:600])
print('RESULT', 'OK' if ok else 'FAILED')
