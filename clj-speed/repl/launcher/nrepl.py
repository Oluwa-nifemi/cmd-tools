#!/usr/bin/env python3
"""usage: nrepl.py PORT CODE -> prints value(s) / out of one nREPL eval"""
import socket, sys
def enc(s):
    b = s.encode(); return str(len(b)).encode() + b':' + b
def dec(f):
    c = f.read(1)
    if c == b'd':
        d = {}
        while True:
            k = dec(f)
            if k is None: return d
            d[k] = dec(f)
    if c == b'l':
        l = []
        while True:
            x = dec(f)
            if x is None: return l
            l.append(x)
    if c == b'i':
        n = b''
        while (ch := f.read(1)) != b'e': n += ch
        return int(n)
    if c == b'e': return None
    while (ch := f.read(1)) != b':': c += ch
    return f.read(int(c)).decode()
s = socket.create_connection(("127.0.0.1", int(sys.argv[1]))); f = s.makefile('rb')
def rt(msg):
    s.sendall(b'd' + b''.join(enc(k) + enc(v) for k, v in msg.items()) + b'e')
    out = []
    while True:
        r = dec(f); out.append(r)
        if 'done' in r.get('status', []): return out
sess = rt({"op": "clone"})[0]["new-session"]
for r in rt({"op": "eval", "code": sys.argv[2], "session": sess}):
    for k in ("value", "out", "err"):
        if k in r: print(r[k], end="" if k != "value" else "\n")
