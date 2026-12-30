#!/usr/bin/env python3
"""Time from process start to the first successful nREPL eval of (+ 1 2).

usage: bench.py [-n RUNS] [-d PROJECT_DIR] [--pre CMD] [--post CMD] -- COMMAND ...
COMMAND must start an nREPL server and leave its port in PROJECT_DIR/.nrepl-port.
After the eval it checks (outside the timed part) how many namespaces are loaded.
The command runs in its own process group, which is stopped after each run."""
import argparse,os,signal,socket,subprocess,sys,time,json,statistics
def enc(d): return b'd'+b''.join(b'%d:%s%d:%s'%(len(k),k,len(v),v) for k,v in sorted((k.encode(),v.encode()) for k,v in d.items()))+b'e'
def dec(f):
    c=f.read(1)
    if not c: raise EOFError
    if c==b'i':
        s=b''
        while (x:=f.read(1))!=b'e': s+=x
        return int(s)
    if c in b'ld':
        o=[]
        while (x:=dec(f)) is not None: o.append(x)
        return o if c==b'l' else dict(zip(o[::2],o[1::2]))
    if c==b'e': return None
    s=c
    while (x:=f.read(1))!=b':': s+=x
    return f.read(int(s)).decode('utf8','replace')
def ev(port,code):
    s=socket.create_connection(('127.0.0.1',port),2); s.settimeout(300); f=s.makefile('rb')
    s.sendall(enc({'op':'eval','code':code,'id':'1'})); val=None
    while True:
        m=dec(f)
        if 'value' in m: val=m['value']
        if 'err' in m or 'ex' in m: print('EVAL ERR',m.get('err') or m.get('ex'),file=sys.stderr)
        if 'done' in m.get('status',[]): s.close(); return val
a=argparse.ArgumentParser(); a.add_argument('-n',type=int,default=3); a.add_argument('-d',default='/workspace/proj'); a.add_argument('--pre'); a.add_argument('--post'); a.add_argument('--timeout',type=int,default=280); a.add_argument('cmd',nargs='+')
o=a.parse_args(); pf=os.path.join(o.d,'.nrepl-port'); T=[]
CHECK='(pr-str [(count (loaded-libs)) (count (filter #(.startsWith (str %) "acme.") (loaded-libs))) (some? (find-ns (quote user))) (some? (resolve (quote user/reset)))])'
for i in range(o.n):
    if o.pre: subprocess.run(o.pre,shell=True,check=True,cwd=o.d)
    if os.path.exists(pf): os.remove(pf)
    log=open('/tmp/bench-last.log','wb'); t=time.perf_counter()
    p=subprocess.Popen(o.cmd,cwd=o.d,stdout=log,stderr=log,stdin=subprocess.DEVNULL,start_new_session=True); ok=None
    try:
        while time.perf_counter()-t<o.timeout:
            try:
                port=int(open(pf).read()); ok=ev(port,'(+ 1 2)'); break
            except (OSError,ValueError,EOFError): 
                if p.poll() not in (None,0): break
                time.sleep(.005)
        dt=time.perf_counter()-t
        if ok!='3': print('FAILED run',i,ok,'see /tmp/bench-last.log'); sys.exit(1)
        T.append(dt); print(f'run {i+1}: {dt:.3f} s  [loaded-libs app-nses user? user/reset?] = {ev(port,CHECK)}',flush=True)
        if o.post: subprocess.run(o.post,shell=True,cwd=o.d)
    finally:
        try: os.killpg(p.pid,signal.SIGKILL)
        except ProcessLookupError: pass
        p.wait()
print(f'n={len(T)} median {statistics.median(T):.3f} s  min {min(T):.3f}  max {max(T):.3f}')
