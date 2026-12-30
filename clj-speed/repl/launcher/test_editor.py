#!/usr/bin/env python3
"""Imitates the editor: sh, a new session, a stdin pipe that never closes, an appended log, a minimal PATH,
no JAVA_HOME, a HOME without shell profiles; then .nrepl-port, describe, clone, eval, kill the group.
The macOS/Homebrew layout is emulated: a brew-style lein wrapper that defaults JAVA_HOME, and a "java"
stub standing in for /usr/bin/java. Needs ./leinlaunch and TOOLS (jdk27, lein, lein.jar)."""
import os, pty, shutil, signal, socket, subprocess, sys, time, select
W = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.environ.get('TOOLS', '/workspace/tools')
T = W + '/ed'
shutil.rmtree(T, ignore_errors=True)
HOME, BIN, CELLAR, NOJDK = T + '/home', T + '/brew/bin', T + '/brew/cellar', T + '/nojdk'
for d in (HOME, BIN, CELLAR, NOJDK, T + '/p/src/app'): os.makedirs(d, exist_ok=True)
os.symlink(os.path.expanduser('~/.m2'), HOME + '/.m2')   # read only: LEIN_OFFLINE is set
open(T + '/stub.rs', 'w').write('''use std::os::unix::process::CommandExt;
fn main() {
    let home = std::env::var("JAVA_HOME").unwrap_or_default();
    let java = std::path::Path::new(&home).join("bin/java");
    if !java.is_file() { eprintln!("Unable to locate a Java Runtime."); std::process::exit(1) }
    let e = std::process::Command::new(java).args(std::env::args_os().skip(1)).exec();
    eprintln!("{}", e); std::process::exit(1)
}''')
subprocess.run(['rustc', '-o', BIN + '/java', T + '/stub.rs'], check=True)
script = open(TOOLS + '/lein').read().replace('\n', '\nLEIN_JAR=' + TOOLS + '/lein.jar\n', 1)
def write(path, text, mode=0o755):
    open(path, 'w').write(text); os.chmod(path, mode)
write(CELLAR + '/lein', script)
def wrapper(jdk): return '#!/bin/bash\nJAVA_HOME="${JAVA_HOME:-%s}" exec "%s/lein"  "$@"\n' % (jdk, CELLAR)
write(BIN + '/lein', wrapper(TOOLS + '/jdk27'))
PROJ = T + '/p'
PORT = PROJ + '/.nrepl-port'
open(PROJ + '/project.clj', 'w').write('''(defproject demo/ed "1"
  :dependencies [[org.clojure/clojure "1.12.7"] [nrepl "1.8.0"]]
  :jvm-opts ["-Xmx300m"]
  :repl-options {:init-ns app.core})
''')
open(PROJ + '/src/app/core.clj', 'w').write('(ns app.core) (def v 41)\n')
ENV = {'HOME': HOME, 'PATH': BIN + ':/usr/bin:/bin:/usr/sbin:/sbin', 'LEIN_OFFLINE': '1', 'LEIN_ROOT': '1',
       'LEINLAUNCH_STUB_JAVA': BIN + '/java', 'LEINLAUNCH_JAVA_HOME_TOOL': '/bin/false'}
FAIL = []
def check(cond, label, extra=''):
    print(('ok   ' if cond else 'FAIL ') + label, extra if not cond else '')
    if not cond: FAIL.append(label)
def sh(cmd, env=ENV, **kw):
    # its own session: no controlling terminal, so lein's client cannot be stopped by job control
    return subprocess.run(['sh', '-c', cmd], env=env, cwd=PROJ, capture_output=True, text=True, timeout=200, start_new_session=True, **kw)

# install, opt in
r = sh('sh %s/install.sh status && sh %s/install.sh install && command -v lein' % (W, W))
check(r.returncode == 0 and os.path.exists(BIN + '/lein.leinlaunch-orig'), 'install in front of the brew lein', r.stdout + r.stderr)

def procs(pg):
    out = subprocess.run(['ps', '-eo', 'pgid=,stat=,pid=,args='], capture_output=True, text=True).stdout
    return [l for l in out.splitlines() if l.split()[0] == str(pg) and not l.split()[1].startswith('Z')]
def benc(d): return b'd' + b''.join(b'%d:%s%d:%s' % (len(k), k.encode(), len(v.encode()), v.encode()) for k, v in sorted(d.items())) + b'e'
def bdec(f):
    c = f.read(1)
    if not c: raise EOFError
    if c == b'e': return None
    if c == b'i':
        n = b''
        while (x := f.read(1)) != b'e': n += x
        return int(n)
    if c in b'ld':
        o = []
        while (x := bdec(f)) is not None: o.append(x)
        return o if c == b'l' else dict(zip(o[::2], o[1::2]))
    while (x := f.read(1)) != b':': c += x
    return f.read(int(c)).decode('utf8', 'replace')
def session(port):
    s = socket.create_connection(('127.0.0.1', port), 5); s.settimeout(60); f = s.makefile('rb')
    def call(msg):
        s.sendall(benc(dict(msg, id='1'))); out = []
        while True:
            m = bdec(f); out.append(m)
            if 'done' in m.get('status', []): return out
    ops = call({'op': 'describe'})[0]['ops']
    sess = call({'op': 'clone'})[0]['new-session']
    vals = [m['value'] for m in call({'op': 'eval', 'code': '[*ns* app.core/v]', 'session': sess}) if 'value' in m]
    s.close()
    return 'eval' in ops and vals == ['[#object[clojure.lang.Namespace' ] or vals
class Editor:
    def __init__(self, cmd, env=ENV):
        self.log = T + '/log'
        if os.path.exists(self.log): os.remove(self.log)
        stale = read_port()
        self.t = time.time()
        self.p = subprocess.Popen(['sh', '-c', '%s >> %s 2>&1' % (cmd, self.log)], cwd=PROJ, env=env, stdin=subprocess.PIPE,
                                  start_new_session=True, preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        if stale: time.sleep(1)     # a real editor may read a stale file in the first instant; see README
        self.port = None
        while time.time() - self.t < 180 and self.p.poll() is None:
            v = read_port()
            if v and v != stale: self.port = int(v); break
            time.sleep(0.01)
        self.took = time.time() - self.t
    def text(self): return open(self.log).read()
    def kill(self, sig):
        os.killpg(self.p.pid, sig)
        end = time.time() + 20
        while time.time() < end:
            self.p.poll()
            if not procs(self.p.pid): break
            time.sleep(0.05)
        left = procs(self.p.pid)
        if left:
            os.killpg(self.p.pid, signal.SIGKILL)
        self.p.wait(); time.sleep(0.1)
        return left
def read_port():
    try: return open(PORT).read().strip()
    except OSError: return ''
def used(ed):
    try: return session(ed.port)
    except Exception as e: return 'error %r' % e
def good(v): return isinstance(v, list) and len(v) == 1 and 'app.core' in v[0] and '41' in v[0]

CACHE = HOME + '/.cache/leinlaunch'
def arrange(mode):
    if os.path.exists(PROJ + '/.leinrc'): os.remove(PROJ + '/.leinrc')
    if mode == 'miss': shutil.rmtree(CACHE, ignore_errors=True)
    if mode == 'fallback': open(PROJ + '/.leinrc', 'w').write('')
for mode in ('miss', 'hit', 'fallback'):
    for cmd in ('lein repl', 'lein repl :headless'):
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGKILL):
            arrange(mode)
            e = Editor(cmd)
            label = '%s, %s, %s' % (mode, cmd, sig.name)
            v = used(e) if e.port else e.text()[-600:]
            alive = e.p.poll() is None
            log = e.text()
            path_ok = {'miss': 'miss (', 'hit': None, 'fallback': 'using plain lein'}[mode]
            path_ok = (path_ok in log) if path_ok else ('miss (' not in log and 'plain lein' not in log)
            left = e.kill(sig) if alive else ['exited early']
            port_left = os.path.exists(PORT)
            check(e.port and good(v) and alive and path_ok and not left and (port_left == False or sig == signal.SIGKILL),
                  label + ' (%.1f s)' % e.took, 'v=%r path_ok=%s left=%r portfile=%s log=%s' % (v, path_ok, left, port_left, log[-500:]))
# after SIGKILL the port file stays; the next start removes it and serves
arrange('hit'); e = Editor('lein repl'); e.kill(signal.SIGKILL); check(os.path.exists(PORT), 'SIGKILL leaves the port file (as with lein)')
stale = read_port(); e = Editor('lein repl')
check(e.port and str(e.port) != stale and good(used(e)), 'next start copes with the stale file'); e.kill(signal.SIGTERM)
open(PORT, 'w').write('1'); p = subprocess.Popen(['sh', '-c', 'lein repl >/dev/null 2>&1'], cwd=PROJ, env=ENV, stdin=subprocess.PIPE, start_new_session=True)
time.sleep(0.05); early = read_port(); t = time.time()
while read_port() in ('1', '') and time.time() - t < 60: time.sleep(0.01)
check(early != '1' and read_port() not in ('1', ''), 'a dead port file is gone within 50 ms of the start', 'early=%r' % early)
os.killpg(p.pid, signal.SIGKILL); p.wait()
# a second REPL in the same folder must not remove the first one's live port file
arrange('hit'); a = Editor('lein repl'); first = read_port()
b = subprocess.Popen(['sh', '-c', 'lein repl > %s/b.log 2>&1' % T], cwd=PROJ, env=ENV, stdin=subprocess.PIPE, start_new_session=True)
time.sleep(0.05); kept = read_port() == first
t = time.time()
while read_port() == first and time.time() - t < 90: time.sleep(0.01)
check(kept and good(used(a)) and read_port() not in ('', first), 'a second REPL leaves a live port file alone, then writes its own')
os.killpg(b.pid, signal.SIGKILL); b.wait(); a.kill(signal.SIGTERM)

# stdin that carries something
if os.path.exists(PORT): os.remove(PORT)
r = sh('echo "(* 6 7)" | lein repl')
check(r.returncode == 0 and '42' in r.stdout and 'silent pipe' not in r.stderr, 'piped forms are evaluated by real lein', r.stdout[-300:] + r.stderr[-300:])
r = sh('printf "(* 6 7)\n" > f.clj; lein repl < f.clj')
check(r.returncode == 0 and '42' in r.stdout, 'redirected file is evaluated by real lein')
r = sh('lein repl < /dev/null')
check(r.returncode == 0 and 'Bye for now' in r.stdout and 'silent pipe' not in r.stderr, '/dev/null: real lein, exits 0', r.stderr[-300:])
r = sh('true | lein repl')
check(r.returncode == 0 and 'silent pipe' not in r.stderr, 'closed pipe (EOF): real lein, exits', r.stderr[-300:])
e = Editor('lein repl'); e.p.stdin.write(b'(* 6 7)\n'); e.p.stdin.flush(); time.sleep(1.5)
check('WARNING: input arrived on stdin' in e.text(), 'input arriving late is reported, not silently dropped', e.text()[-300:])
e.kill(signal.SIGTERM)
# a terminal gets real lein
pid, fd = pty.fork()
if pid == 0:
    os.chdir(PROJ); os.execve('/bin/sh', ['sh', '-c', 'exec lein repl'], ENV)
out, t = b'', time.time()
while time.time() - t < 120 and b'=>' not in out:
    if select.select([fd], [], [], 1)[0]:
        try: out += os.read(fd, 4096)
        except OSError: break
check(b'REPL-y' in out and b'silent pipe' not in out, 'with a terminal: real lein and its client', repr(out[-300:]))
os.killpg(pid, signal.SIGKILL); os.waitpid(pid, 0)
# every other task passes through, with its exit status
r = sh('lein version'); check(r.returncode == 0 and 'Leiningen 2.12.0' in r.stdout and 'leinlaunch' not in r.stderr, 'lein version passes through', r.stderr)
r1 = sh('lein no-such-task'); r2 = sh('%s/lein.leinlaunch-orig no-such-task' % BIN)
check(r1.returncode == r2.returncode != 0 and r1.stdout == r2.stdout and r1.stderr == r2.stderr, 'unknown task: same status and output')
r = sh('lein plan'); check('leinlaunch' not in r.stderr, '"lein plan" is lein\'s word, not ours', r.stderr[-200:])
# found through a symlink, and a second copy of the launcher earlier on PATH does not loop
os.makedirs(T + '/l'); os.symlink(BIN + '/lein', T + '/l/lein'); os.remove(HOME + '/.config/leinlaunch/real-lein')
env2 = dict(ENV, PATH=T + '/l:' + T + '/brew/cellar:' + ENV['PATH'], JAVA_HOME=TOOLS + '/jdk27')  # the bare script sets no JDK itself
r = sh('lein version', env2); check(r.returncode == 0 and 'Leiningen 2.12.0' in r.stdout, 'no real-lein record: found on PATH, skipping ourselves (also through a symlink)', r.stderr)
env3 = dict(ENV, LEINLAUNCH_LEIN=BIN + '/lein')
r = sh('lein version', env3); check(r.returncode == 127 and 'calling back' in r.stderr, 'self-recursion is stopped with a message', r.stderr[-200:])
sh('sh %s/install.sh install' % W)
# no JDK: wrapper default points nowhere, java_home finds none
write(BIN + '/lein.leinlaunch-orig', wrapper(NOJDK)); arrange('hit')
for cmd in ('lein repl', 'lein repl :headless'):
    e = Editor(cmd)
    end = time.time() + 10       # the end of its output can come before its exit status
    while (e.p.poll() is None or procs(e.p.pid)) and time.time() < end: time.sleep(0.05)
    lines = [l for l in e.text().splitlines() if l.startswith('leinlaunch: using plain lein')]
    check(e.port is None and e.p.poll() not in (None, 0) and len(lines) == 1 and 'no JDK found' in lines[0] and not procs(e.p.pid),
          'no JDK, %s: one line, then lein\'s own failure' % cmd, e.text()[-500:])
    print('     ', lines[:1])
write(BIN + '/lein.leinlaunch-orig', wrapper(TOOLS + '/jdk27'))
# editor and shell tool: which plans do they use
arrange('miss'); e = Editor('lein repl'); e.kill(signal.SIGTERM)
def plans(): return sorted(f for d, _, fs in os.walk(CACHE) if '/rel' not in d for f in fs if f.endswith('.plan'))
one = plans()
shell = dict(ENV, PATH=ENV['PATH'] + ':/usr/local/games', TERM='xterm', SHELL='/bin/zsh', EDITOR='vi')
e = Editor('lein repl :headless', shell); e.kill(signal.SIGTERM)
check(plans() == one and 'miss (' not in e.text(), 'other PATH, TERM, shell: same plan')
e = Editor('lein repl', dict(ENV, LANG='en_US.UTF-8')); check(e.port and good(used(e)), 'other locale works'); e.kill(signal.SIGTERM)
check(len(plans()) == 2, 'other locale: a second plan', plans())
r = sh('sh %s/install.sh uninstall && cat %s/lein' % (W, BIN))
check(r.returncode == 0 and r.stdout.endswith(wrapper(TOOLS + '/jdk27')) and not os.path.exists(BIN + '/lein.leinlaunch-orig'), 'uninstall restores the original', r.stdout + r.stderr)
print('FAIL=%d' % len(FAIL))
