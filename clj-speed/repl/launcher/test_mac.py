#!/usr/bin/env python3
"""What kept the first start in a new worktree from being a hit on the user's Mac, all together: Homebrew's lein
wrapper and layout, no LEINLAUNCH_* variable, :java-source-paths inside src, an unread plugin in a profile, and a
first worktree that plain lein had already compiled. Then every unsafe variation, which must miss or fall back.
Linux imitation of the Homebrew layout. Needs ./leinlaunch and TOOLS (jdk27, lein, lein.jar); the first run
downloads the plugin into its own repository. Keeps its files in launcher/mt."""
import fcntl, os, re, shutil, signal, socket, subprocess, sys, time, zipfile
W = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.environ.get('TOOLS', '/workspace/tools')
JDK = os.path.realpath(TOOLS + '/jdk27')
T = W + '/mt'
os.makedirs(T, exist_ok=True)
LOCK = open(T + '/.lock', 'w')
try: fcntl.flock(LOCK, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError: sys.exit('another test_mac.py is using ' + T)
for d in ('real', 'brew', 'cache', 'wt', 'fake', 'home/.cache', 'home/.config', 'home/.lein'): shutil.rmtree(T + '/' + d, ignore_errors=True)
HOME, BREW = T + '/home', T + '/brew'
FAIL = []
def check(cond, label, extra=''):
    print(('ok   ' if cond else 'FAIL ') + label, '' if cond else str(extra)[-1500:], flush=True)
    if not cond: FAIL.append(label)
def write(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w') as f: f.write(text)
    os.chmod(path, mode)
def read(path):
    try:
        with open(path, errors='replace') as f: return f.read()
    except OSError: return ''

if not os.path.isdir(HOME + '/.m2'):
    os.makedirs(HOME + '/.m2/repository/org')
    R = os.path.expanduser('~/.m2/repository')
    for d in ('org/clojure', 'org/nrepl', 'nrepl'):
        if os.path.isdir(R + '/' + d): shutil.copytree(R + '/' + d, HOME + '/.m2/repository/' + d, symlinks=True)

# ---------- Homebrew's layout ----------
def cellar(v): return BREW + '/Cellar/leiningen/' + v
def install_lein(v):
    """A keg: libexec/bin/lein is the real script, bin/lein the wrapper, brew/bin/lein a symlink to it."""
    jar = cellar(v) + '/libexec/leiningen-%s-standalone.jar' % v
    os.makedirs(os.path.dirname(jar), exist_ok=True)
    shutil.copy(TOOLS + '/lein.jar', jar)
    script = read(TOOLS + '/lein')
    if re.search(r'(?m)^LEIN_JAR=.*$', script): script = re.sub(r'(?m)^LEIN_JAR=.*$', 'LEIN_JAR=' + jar, script)
    else: script = script.replace('\n', '\nLEIN_JAR=' + jar + '\n', 1)
    write(cellar(v) + '/libexec/bin/lein', script, 0o755)
    write(cellar(v) + '/bin/lein', wrapper_text(v), 0o755)
    os.makedirs(BREW + '/bin', exist_ok=True)
OPT = BREW + '/opt/openjdk'
OPTHOME = OPT + '/libexec/openjdk.jdk/Contents/Home'
def wrapper_text(v, home=OPTHOME):
    return ('#!/bin/bash\nJAVA_HOME="${JAVA_HOME:-%s}" JAVA_CMD="${JAVA_CMD:-${JAVA_HOME:-%s}/bin/java}" exec "%s/libexec/bin/lein"  "$@"\n'
            % (home, home, cellar(v)))
def install_jdk(v, copy=False):
    d = BREW + '/Cellar/openjdk/' + v + '/libexec/openjdk.jdk/Contents'
    os.makedirs(d, exist_ok=True)
    if copy: subprocess.run(['cp', '-a', JDK, d + '/Home'], check=True)
    else: os.symlink(JDK, d + '/Home')
    if os.path.islink(OPT): os.remove(OPT)
    os.makedirs(BREW + '/opt', exist_ok=True)
    os.symlink('../Cellar/openjdk/' + v, OPT)
V = '2.13.0'
install_jdk('27'); install_lein(V)
os.symlink('../Cellar/leiningen/%s/bin/lein' % V, BREW + '/bin/lein')

# ---------- the project ----------
KONDO = '[com.github.clj-kondo/lein-clj-kondo "2026.04.15"]'
# the project is reached through a symlink, as under /tmp and /var on macOS; lein decides what that means
os.makedirs(T + '/real/wt')
if not os.path.islink(T + '/link'): os.symlink('real', T + '/link')
P = T + '/link/main'
PROJECT = '''(defproject demo/mac "0.1.0"
  :dependencies [[org.clojure/clojure "1.12.7"] [nrepl "1.8.0"]]
  :java-source-paths ["src/java"]
  :jvm-opts ["-Xmx300m"]
  :repl-options {:init-ns app.core}
  :profiles {:dev {:plugins [%s]}})
''' % KONDO
write(P + '/project.clj', PROJECT)
write(P + '/src/app/core.clj', '(ns app.core (:require [app.math :as m]) (:import pkg.X))\n(def v [(X/hi) (m/check)])\n')
# macro-heavy primitive code, the kind an image compiler has got wrong
write(P + '/src/app/math.clj', '''(ns app.math)
(set! *unchecked-math* :warn-on-boxed)
(defmacro sum-to [n [i] & body]
  `(let [end# (long ~n)]
     (loop [~i 0 acc# 0]
       (if (< ~i end#) (recur (unchecked-inc ~i) (unchecked-add acc# (long (do ~@body)))) acc#))))
(defmacro dfold [x n]
  `(loop [i# 0 a# (double ~x)]
     (if (< i# (long ~n)) (recur (inc i#) (+ a# (if (even? i#) 0.5 (if (pos? a#) 1.5 -1.5)))) a#)))
(defmacro deffn [name op]
  (let [k (with-meta 'k {:tag 'long})]
    `(defn ~name ~(with-meta [k] {:tag 'long})
       (if (zero? ~'k) 1 (~op ~'k (if (neg? ~'k) -3 3))))))
(deffn triple unchecked-multiply)
(deffn shift unchecked-add)
(defn scaled ^double [^double x {:keys [^double scale offset] :or {scale 2.0 offset 1.0}}]
  (+ (* x (double scale)) (if (pos? x) (double offset) (- (double offset)))))
(defn check []
  [(sum-to 100 [i] (if (odd? i) (triple i) (shift i))) (dfold 0.25 41) (scaled 3.0 {}) (scaled -2.0 {:scale 0.5 :offset 4.0})
   (unchecked-multiply Long/MAX_VALUE 3) (let [a (triple 7) b (dfold 1.0 3)] (+ b (if (> a 20) a (- a))))])
''')
write(P + '/src/java/pkg/X.java', 'package pkg;\npublic class X { public static String hi() { return Y.word(); } }\n')
write(P + '/src/java/pkg/Y.java', 'package pkg;\nclass Y { static String word() { return "from-java"; } }\n')
write(P + '/.gitignore', '.nrepl-port\ntarget/\n')
def git(args, cwd=P): subprocess.run('git -c user.name=x -c user.email=x@x ' + args, shell=True, cwd=cwd, check=True, capture_output=True)
git('init -q -b main'); git('add -A'); git('commit -qm one')

ENV = {'HOME': HOME, 'PATH': BREW + '/bin:/usr/bin:/bin:/usr/sbin:/sbin', 'LEIN_ROOT': '1', 'LEIN_OFFLINE': '1',
       'LANG': 'C.UTF-8', 'LEIN_JVM_OPTS': '-Duser.home=' + HOME}
LL = W + '/leinlaunch'   # the same program, for "plan"
def run(cmd, cwd=P, env=ENV, timeout=600):
    return subprocess.run(cmd, cwd=cwd, env=dict(env, PWD=cwd), capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=timeout, start_new_session=True)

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
def evaluate(port, code):
    s = socket.create_connection(('127.0.0.1', port), 5); s.settimeout(120); f = s.makefile('rb')
    def call(msg):
        s.sendall(benc(dict(msg, id='1'))); out = []
        while True:
            m = bdec(f); out.append(m)
            if 'done' in m.get('status', []): return out
    sess = call({'op': 'clone'})[0]['new-session']
    vals = [m['value'] for m in call({'op': 'eval', 'code': code, 'session': sess}) if 'value' in m]
    s.close()
    return vals[-1] if vals else None
CODE = ('[app.core/v (System/getenv "JAVA_HOME") (System/getenv "JAVA_CMD") (System/getProperty "java.home") (System/getenv "PWD") '
        '(System/getProperty "user.dir") (System/getProperty "java.class.path") (.getAbsolutePath (clojure.java.io/file "x")) '
        '(str (clojure.java.io/resource "app/core.clj")) *compile-path*]')
def repl(cwd=P, env=ENV, cmd=('lein', 'repl', ':headless'), code=CODE):
    """Starts a REPL, evaluates, ends its process group. Returns (value, output)."""
    port, log = cwd + '/.nrepl-port', T + '/repl.log'
    for f in (port, log):
        if os.path.exists(f): os.remove(f)
    with open(log, 'w') as out:
        p = subprocess.Popen(cmd, cwd=cwd, env=dict(env, PWD=cwd), stdin=subprocess.DEVNULL, stdout=out, stderr=out, start_new_session=True)
    v, end = None, time.time() + 600
    try:
        while time.time() < end and p.poll() is None and not read(port).strip(): time.sleep(0.05)
        if read(port).strip(): v = evaluate(int(read(port)), code)
    except Exception as e: v = 'error %r' % e
    finally:
        try: os.killpg(p.pid, signal.SIGTERM)
        except OSError: pass
        try: p.wait(20)
        except subprocess.TimeoutExpired: os.killpg(p.pid, signal.SIGKILL); p.wait()
    return v, read(log)
CACHE = HOME + '/.cache/leinlaunch'
def stored(cache=CACHE, name='javac'):
    rel = cache + '/rel'
    return [rel + '/' + d + '/' + name for d in (os.listdir(rel) if os.path.isdir(rel) else []) if os.path.exists(rel + '/' + d + '/' + name)]
def wait_javac(cache=CACHE, name='javac'):
    end = time.time() + 600
    while time.time() < end and not stored(cache, name): time.sleep(0.5)
    return stored(cache, name)
def classes(wt): return {f: os.stat(os.path.join(d, f)).st_mtime_ns for d, _, fs in os.walk(wt + '/target') for f in fs if f.endswith('.class')}
def worktree(name, base='link'):
    d = T + '/' + base + '/wt/' + name
    shutil.rmtree(d, ignore_errors=True); git('worktree prune'); git('worktree add -q --detach ' + d)
    return d
def plan(wt, env=ENV, *args):
    r = run([LL, 'plan'] + list(args or ('repl', ':headless')), wt, env)
    return r.returncode, r.stdout.strip(), r.stderr.strip()

# ---------- plain lein first: fetches the plugin, compiles the first worktree ----------
online = {k: v for k, v in ENV.items() if k != 'LEIN_OFFLINE'}
r = run(['lein', 'deps'], env=online); check(r.returncode == 0, 'plain lein fetches dependencies and plugin', r.stderr)
r = run(['lein', 'javac']); check(r.returncode == 0 and classes(P), 'plain lein compiles the first worktree', r.stderr)
plain, out = repl(); check(plain and '"from-java"' in plain, 'plain lein REPL', out)

# ---------- install as "lein", as the user does ----------
r = run(['sh', W + '/install.sh', 'install', BREW + '/bin']); check(r.returncode == 0, 'installed in front of the Homebrew lein', r.stderr)
before = classes(P)
v, out = repl()
check('miss (' in out and v == plain, 'first start: a miss, same REPL as plain lein', (v, plain, out))
check('javac output not kept' not in out and 'not cached' not in out and 'plain lein' not in out, 'nothing is given up', out)
js = wait_javac()
check(len(js) == 1 and any(f.endswith('X.class') for _, _, fs in os.walk(js[0]) for f in fs),
      'javac ran in the background into the cache', [read(f) for f in stored(name='javac.log') + stored(name='javac-failed')])
check(classes(P) == before, 'the background run left the first worktree alone', (before, classes(P)))
v, out = repl(); check(v == plain and 'leinlaunch' not in out, 'second start in the same worktree: a silent hit', (v, out))
def rel(v, wt): return v and v.replace(os.path.realpath(wt), '@PHYSICAL@').replace(wt, '@AS-SPELLED@')
check(plain and '@' in rel(plain, P), 'plain lein in a symlinked worktree uses a path we can tell apart', plain)
w = worktree('new')
v, out = repl(w)
check(rel(v, w) == rel(plain, P) and 'reusing the plan' in out and 'miss' not in out and 'Compiling' not in out,
      'first start in the next new worktree: a hit, without lein and without javac', (v, out))
def norm(p): return [re.sub(r'form-init[0-9-]*\.clj', 'form-initN.clj', l) for l in read(p).splitlines() if not l.startswith('end\t')]
def tree(wt): return sorted(os.path.relpath(os.path.join(d, f), wt) for d, ds, fs in os.walk(wt) for f in ds + fs
                            if not re.search(r'(^|/)(\.git|\.nrepl-port)$|/stale(/|$)', os.path.join(d, f)[len(wt):]))
def poms(wt): return [read(os.path.join(wt, f)).split('\n') for f in tree(wt) if f.endswith('pom.properties')]
def prove(base, label):
    """The same new worktree twice: once from the sibling's plan, once by real lein."""
    w = worktree('moved', base); rc, pf, err = plan(w)
    check(rc == 0, 'plan for another new worktree (' + label + ')', err)
    moved, mtree, mpoms = norm(pf) if rc == 0 else [], tree(w), poms(w)
    w = worktree('moved', base)
    shutil.move(CACHE, T + '/cache/kept'); v, out = repl(w); rc, pf, err = plan(w)
    real = norm(pf) if rc == 0 else []
    shutil.rmtree(CACHE); shutil.move(T + '/cache/kept', CACHE)
    # the key includes the Java sources' own stamps here, and the recreated folder has new ones
    def content(lines): return [l for l in lines if not l.startswith(('stamp\t', 'key\t'))], [l.split('\t')[:3] for l in lines if l.startswith('stamp\t')]
    check(rc == 0 and content(moved) == content(real), 'the moved plan equals the plan real lein makes there (' + label + ')',
          [x for x in zip(content(moved)[0], content(real)[0]) if x[0] != x[1]][:5])
    check(mtree == tree(w) and mpoms == poms(w), 'the tree equals the one real lein leaves (' + label + ')', (set(mtree) ^ set(tree(w)), mpoms, poms(w)))

prove('link', 'spelled through the symlink')
prove('real', 'spelled physically')
# the other direction: recorded under the physical spelling, then started through the symlink
shutil.rmtree(CACHE)
phys = worktree('origin', 'real')
r = run(['lein', 'javac'], phys)
wp, o0 = repl(phys, cmd=(BREW + '/bin/lein.leinlaunch-orig', 'repl', ':headless'))
v, o1 = repl(phys)
check(wp and v == wp and 'miss (' in o1, 'a compiled worktree spelled physically: miss, as plain lein', (wp, v, o1))
check(bool(wait_javac()), 'javac runs in the background for it')
for base in ('link', 'real'):
    w = worktree('sib', base)
    v, o = repl(w)
    want, o0 = repl(w, cmd=(BREW + '/bin/lein.leinlaunch-orig', 'repl', ':headless'))
    check(want and v == want and 'reusing the plan' in o and 'miss' not in o, 'its sibling spelled %s: a hit, as plain lein there' % base, (v, want, o))
v, o = repl(T + '/link/wt/origin')
check(rel(v, T + '/link/wt/origin') and 'leinlaunch' not in o, 'the same worktree by its other spelling: a silent hit', (v, o))
v2, o = repl(T + '/link/wt/origin', cmd=(BREW + '/bin/lein.leinlaunch-orig', 'repl', ':headless'))
check(v == v2, 'and equal to plain lein there', (v, v2))

# ---------- the wrapper's variables: exactly what the shell gives lein ----------
for label, extra in (('JAVA_HOME set', {'JAVA_HOME': JDK}), ('JAVA_HOME empty', {'JAVA_HOME': ''}),
                     ('JAVA_CMD set', {'JAVA_CMD': JDK + '/bin/java'}), ('JAVA_CMD empty', {'JAVA_CMD': ''}),
                     ('both set', {'JAVA_HOME': JDK, 'JAVA_CMD': OPTHOME + '/bin/java'})):
    e = dict(ENV, **extra)
    want, o0 = repl(env=e, cmd=(BREW + '/bin/lein.leinlaunch-orig', 'repl', ':headless'))
    a, o1 = repl(env=e); b, o2 = repl(env=e)
    check(want and a == want and b == want and 'miss (' in o1 and 'leinlaunch' not in o2, label + ': miss, then hit, as plain lein', (want, a, b, o1, o2))
# the inner default is never used by bash, whatever it says
write(cellar(V) + '/bin/lein', wrapper_text(V).replace(':-%s}/bin/java' % OPTHOME, ':-/nowhere}/bin/java'), 0o755)
want, o0 = repl(cmd=(BREW + '/bin/lein.leinlaunch-orig', 'repl', ':headless'))
a, o1 = repl(); b, o2 = repl()
check(want and a == want and b == want and 'leinlaunch' not in o2, 'another inner default: still what bash does', (want, a, b, o1, o2))
write(cellar(V) + '/bin/lein', wrapper_text(V), 0o755)
rc, _, err = plan(P); check(rc == 0, 'original wrapper: hit again', err)

# ---------- anything else in the wrapper falls back ----------
good = wrapper_text(V)
for label, text in (('an extra line', good + 'true\n'), ('a line before', good.replace('\nJAVA_HOME=', '\nexport X=1\nJAVA_HOME=')),
                    ('a command substitution', good.replace('JAVA_HOME:-' + OPTHOME + '}"', 'JAVA_HOME:-$(echo /x)}"', 1)),
                    ('another JAVA_CMD', good.replace('/bin/java}" exec', '/bin/java11}" exec')),
                    ('- instead of :-', good.replace('JAVA_CMD:-', 'JAVA_CMD-')), ('/bin/sh', good.replace('#!/bin/bash', '#!/bin/sh')),
                    ('extra argument', good.replace('"$@"', '-U "$@"'))):
    write(cellar(V) + '/bin/lein', text, 0o755)
    rc, _, err = plan(P)
    check(rc == 3 and 'using plain lein' in err and 'set LEINLAUNCH_LEIN' in err and len(err.splitlines()) == 1, 'wrapper with %s: plain lein, says what to do' % label, (rc, err))
write(cellar(V) + '/bin/lein', good, 0o755)

# ---------- upgrades ----------
script = read(cellar(V) + '/libexec/bin/lein')
write(cellar(V) + '/libexec/bin/lein', script + '\n# changed\n', 0o755)
rc, _, err = plan(P); check(rc == 3 and 'miss' in err, 'the lein script behind the wrapper changed: miss', err)
write(cellar(V) + '/libexec/bin/lein', script, 0o755)
install_lein('2.13.1'); os.remove(BREW + '/bin/lein.leinlaunch-orig'); os.symlink('../Cellar/leiningen/2.13.1/bin/lein', BREW + '/bin/lein.leinlaunch-orig')
rc, _, err = plan(P); check(rc == 3 and 'miss' in err, 'lein upgraded (new Cellar path): miss', err)
os.remove(BREW + '/bin/lein.leinlaunch-orig'); os.symlink('../Cellar/leiningen/%s/bin/lein' % V, BREW + '/bin/lein.leinlaunch-orig')
rc, _, err = plan(P); check(rc == 0, 'and back: hit', err)
install_jdk('27.0.2', copy=True)
rc, _, err = plan(P); check(rc == 3 and 'miss' in err, 'openjdk upgraded behind opt/openjdk: miss', err)
os.remove(OPT); os.symlink('../Cellar/openjdk/27', OPT); shutil.rmtree(BREW + '/Cellar/openjdk/27.0.2')
rc, _, err = plan(P); check(rc == 0, 'and back: hit', err)

# ---------- Java sources ----------
def refused(label, want, change):
    w = worktree('bad'); change(w); rc, _, err = plan(w)
    check(rc == 3 and want in err and not classes(w), label, (rc, err))
refused('a changed Java source in a new worktree: miss', 'miss', lambda w: write(w + '/src/java/pkg/Y.java', 'package pkg;\nclass Y { static String word() { return "other"; } }\n'))
refused('an extra Java file inside the Java folder: miss', 'miss', lambda w: write(w + '/src/java/pkg/Z.java', 'package pkg;\nclass Z {}\n'))
refused('a .java outside :java-source-paths, on the classpath: not reused', 'outside :java-source-paths', lambda w: write(w + '/src/app/Stray.java', 'class Stray {}\n'))
refused('a .class outside :java-source-paths, on the classpath: not reused', 'outside :java-source-paths', lambda w: write(w + '/src/pkg/Y.class', 'x'))

# ---------- plugins ----------
M2 = HOME + '/.m2/repository'
def jar(g, a, entries, deps=()):
    d = '%s/%s/%s/1.0' % (M2, g.replace('.', '/'), a)
    shutil.rmtree(d, ignore_errors=True); os.makedirs(d)
    with zipfile.ZipFile('%s/%s-1.0.jar' % (d, a), 'w') as z:
        for n in ['META-INF/MANIFEST.MF'] + list(entries): z.writestr(n, '(ns x)\n')
    dx = ''.join('<dependency><groupId>%s</groupId><artifactId>%s</artifactId><version>1.0</version></dependency>' % x for x in deps)
    write('%s/%s-1.0.pom' % (d, a), '<project><groupId>%s</groupId><artifactId>%s</artifactId><version>1.0</version><dependencies>%s</dependencies></project>' % (g, a, dx))
def plugin(label, entries, ok, dep=None, depdep=None):
    jar('demo.t', 'lein-t', entries, [('demo.t', 'dep')] if dep is not None else [])
    if dep is not None: jar('demo.t', 'dep', dep, [('demo.t', 'dep2')] if depdep is not None else [])
    if depdep is not None: jar('demo.t', 'dep2', depdep)
    w = worktree('plug')
    write(w + '/project.clj', PROJECT.replace(KONDO, KONDO + ' [demo.t/lein-t "1.0"]'))
    rc, _, err = plan(w)
    if ok: check(rc == 3 and 'miss' in err and 'plain lein' not in err, 'plugin ' + label + ': accepted', err)
    else: check(rc == 3 and 'plain lein' in err and 'trusted-plugins' in err and len(err.splitlines()) == 1, 'plugin ' + label + ': plain lein, says what to do', err)
plugin('with only a task', ['leiningen/t.clj', 'leiningen/t/util.clj', 'project.clj'], True, dep=['demo/dep.clj', 'META-INF/services/x'])
plugin('with a .plugin namespace', ['leiningen/t.clj', 'lein_t/plugin.clj'], False)
plugin('with an AOT .plugin namespace', ['lein_t/plugin__init.class'], False)
plugin('with profiles', ['leiningen/t.clj', 'lein-t/profiles.clj'], False)
plugin('with wagons', ['leiningen/t.clj', 'leiningen/wagons.clj'], False)
plugin('with data_readers', ['leiningen/t.clj', 'data_readers.clj'], False)
plugin('replacing a built-in task', ['leiningen/repl.clj'], False)
plugin('replacing a task through leiningen.plugin<name>', ['leiningen/pluginrepl.clj'], False)
plugin('with code outside leiningen/', ['leiningen/t.clj', 'helper/core.clj'], False)
plugin('with a service file', ['leiningen/t.clj', 'META-INF/services/x'], False)
plugin('whose dependency has wagons', ['leiningen/t.clj'], False, dep=['leiningen/wagons.clj'])
plugin('whose dependency has its .plugin namespace', ['leiningen/t.clj'], False, dep=['lein_t/plugin.clj'])
plugin('whose dependency has another plugin\'s profiles', ['leiningen/t.clj'], False, dep=['lein-clj-kondo/profiles.clj'])
plugin('whose dependency\'s dependency has wagons', ['leiningen/t.clj'], False, dep=[], depdep=['leiningen/wagons.clj'])
shutil.rmtree(M2 + '/demo', ignore_errors=True)

# ---------- the background run fails: nothing changes ----------
write(cellar(V) + '/libexec/bin/lein', script.replace('\n', '\n[ "$1" = update-in ] && exit 1\n', 1), 0o755)
shutil.rmtree(CACHE, ignore_errors=True)
v, out = repl()   # P is compiled: lein runs no javac
failed = wait_javac(name='javac-failed')
check(v and len(failed) == 1 and not stored(), 'a failing background javac stores nothing', (out, failed))
w = worktree('after-failure'); rc, _, err = plan(w)
check(rc == 3 and 'the background javac run failed' in err and 'delete' in err, 'and the next worktree is told why', err)
v2, out = repl(); check(v2 == v and 'leinlaunch' not in out, 'while this one still hits', out)
write(cellar(V) + '/libexec/bin/lein', script, 0o755)

# ---------- with the image start, as ./install.sh sets it up ----------
r = subprocess.run(['bash', W + '/../build.sh', T + '/cache/bin'], capture_output=True, text=True)
check(r.returncode == 0, 'build.sh', r.stdout + r.stderr)
shutil.rmtree(CACHE, ignore_errors=True)
write(HOME + '/.config/leinlaunch/image-tool', T + '/cache/bin/img/bin/clj-image\n')
ie = dict(ENV)
IMG = '[(app.math/check) (string? (System/getProperty "img.idx"))]'
v, o = repl(env=ie, code=IMG)
check(v and v.endswith('false]'), 'image enabled, none built: from source', (v, o))
end = time.time() + 600
def ready(): return any('meta' in fs for d, _, fs in os.walk(HOME + '/.cache/leinlaunch-images') if '/gen-' in d)
while time.time() < end and not ready(): time.sleep(1)
w = worktree('img')
v2, o = repl(w, env=ie, code=IMG)
check(v2 == (v or '').replace('false]', 'true]'), 'a new worktree from the image: the macro-heavy code gives the same values', (v, v2, o))
shutil.rmtree(HOME + '/.cache/leinlaunch-images', ignore_errors=True)
os.remove(HOME + '/.config/leinlaunch/image-tool')

print('FAIL=%d' % len(FAIL))
sys.exit(1 if FAIL else 0)
