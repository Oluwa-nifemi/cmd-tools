#!/usr/bin/env python3
"""what does real "lein repl" do without a terminal? run from anywhere"""
import os, signal, subprocess, time, socket
W = os.path.dirname(os.path.abspath(__file__)); D = W + '/t/exp'
os.makedirs(D + '/src', exist_ok=True)
open(D + '/project.clj', 'w').write('(defproject demo/exp "1" :dependencies [[org.clojure/clojure "1.12.7"] [nrepl "1.8.0"]] :jvm-opts ["-Xmx300m"])\n')
env = dict(os.environ, LEIN_HOME=W + '/t/exphome', LEIN_OFFLINE='1')
def group(pg):
    r = subprocess.run(['ps', '-eo', 'pgid=,pid=,args='], capture_output=True, text=True).stdout
    return [l for l in r.splitlines() if l.split()[0] == str(pg)]
def pf(): return os.path.exists(D + '/.nrepl-port')
for case, args, sig in [('silent', ['repl'], signal.SIGINT), ('silent', ['repl'], signal.SIGTERM), ('forms', ['repl'], None), ('devnull', ['repl'], None), ('silent', ['repl', ':headless'], signal.SIGINT)]:
    if pf(): os.remove(D + '/.nrepl-port')
    log = open(D + '/log', 'w')
    stdin = subprocess.DEVNULL if case == 'devnull' else subprocess.PIPE
    p = subprocess.Popen(['lein'] + args, cwd=D, env=env, stdin=stdin, stdout=log, stderr=log, start_new_session=True,
                         preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
    if case == 'forms':
        p.stdin.write(b'(+ 40 2)\n(println "SECOND")\n'); p.stdin.close()
    t = time.time(); port_at = None
    while time.time() - t < 90 and p.poll() is None:
        if pf() and port_at is None:
            port_at = time.time() - t
            if case == 'silent': time.sleep(8); break
        time.sleep(0.05)
    print('==', case, ' '.join(args), 'port file after', port_at and round(port_at, 1), 'exit', p.poll(), 'alive', len(group(p.pid)))
    if sig and p.poll() is None:
        os.killpg(p.pid, sig); time.sleep(5); p.poll()
        print('   after', sig.name, 'to group: processes left', len(group(p.pid)), 'portfile', pf(), [l[:90] for l in group(p.pid)])
    try: os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError: pass
    p.wait()
    print('   log:', open(D + '/log').read().replace('\n', ' | ')[:700])
