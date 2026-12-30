#!/usr/bin/env python3
"""repl_eval.py [options] -- COMMAND...   starts COMMAND (which must start an nREPL server and write .nrepl-port in
the current directory), evaluates the forms over nREPL, writes everything the process printed to --log, stops it."""
import argparse, os, signal, socket, subprocess, sys, time

def enc(d):
    return b'd' + b''.join(b'%d:%s%d:%s' % (len(k), k, len(v), v)
                           for k, v in sorted((k.encode(), v.encode()) for k, v in d.items())) + b'e'

def dec(f):
    c = f.read(1)
    if not c: raise EOFError
    if c == b'i':
        s = b''
        while True:
            x = f.read(1)
            if x == b'e': return int(s)
            s += x
    if c in (b'l', b'd'):
        o = []
        while True:
            x = dec(f)
            if x is None: break
            o.append(x)
        return o if c == b'l' else dict(zip(o[::2], o[1::2]))
    if c == b'e': return None
    s = c
    while True:
        x = f.read(1)
        if x == b':': break
        s += x
    return f.read(int(s)).decode('utf8', 'replace')

def ev(port, code, timeout):
    s = socket.create_connection(('127.0.0.1', port), 10); s.settimeout(timeout); f = s.makefile('rb')
    s.sendall(enc({'op': 'eval', 'code': code, 'id': '1'})); out = []
    while True:
        m = dec(f)
        for k in ('value', 'out', 'err', 'ex'):
            if k in m: out.append('%s: %s' % (k, m[k]))
        if 'done' in m.get('status', []):
            s.close(); return '\n'.join(out)

a = argparse.ArgumentParser()
a.add_argument('--log', required=True); a.add_argument('-e', action='append', default=[])
a.add_argument('--timeout', type=int, default=3000); a.add_argument('cmd', nargs='+')
o = a.parse_args()
if os.path.exists('.nrepl-port'): os.remove('.nrepl-port')
log = open(o.log, 'wb')
p = subprocess.Popen(o.cmd, stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
rc = 0
try:
    t0 = time.time()
    while True:
        try:
            port = int(open('.nrepl-port').read()); ev(port, '1', 300); break
        except (OSError, ValueError, EOFError):
            if p.poll() is not None or time.time() - t0 > 600: sys.exit('no REPL; see ' + o.log)
            time.sleep(.2)
    print('up after %.1f s' % (time.time() - t0), flush=True)
    for code in o.e:
        r = ev(port, code, o.timeout); print(r[:3000], flush=True)
finally:
    try: os.killpg(p.pid, signal.SIGTERM)
    except ProcessLookupError: pass
    try: p.wait(20)
    except subprocess.TimeoutExpired: os.killpg(p.pid, signal.SIGKILL)
