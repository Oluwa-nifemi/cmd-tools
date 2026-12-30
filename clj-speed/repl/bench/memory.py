#!/usr/bin/env python3
"""Memory and idle cost of what the package runs. usage: memory.py FULLDIR [RUNS]     FULLDIR is a finished bench/full.sh WORKDIR.
RUNS (3) times each: a REPL started plainly by lein and one from the image (resident memory once it answers), the keeper process behind it
(resident memory and CPU time over 60 idle seconds), and a build of the whole image into an empty cache (largest resident memory of one
of its processes, as the kernel reports it to the parent). Linux and macOS; run on Linux only."""
import subprocess,os,sys,time,signal,resource,shutil,statistics as st
W=os.path.abspath(sys.argv[1]); N=int(sys.argv[2]) if len(sys.argv)>2 else 3; D=W+'/main'; pf=D+'/.nrepl-port'; LOG='/tmp/memory-last.log'
env=dict(os.environ,LEIN_HOME=W+'/lein-home',FASTLEIN_CACHE=W+'/cache',LC_CTYPE=os.environ.get('LC_CTYPE','en_US.UTF-8'),LEIN_SILENT='1',FASTLEIN_NO_PREPARE='1'); env.pop('LEINLAUNCH_NO_BUILD',None)
def ps(): return [l.split(None,4) for l in subprocess.run(['ps','-axww','-o','pid=,pgid=,rss=,time=,args='],capture_output=True,text=True).stdout.splitlines()]
def secs(t):
    d,_,t=t.rpartition('-'); s=0
    for x in t.split(':'): s=s*60+float(x)
    return s+86400*int(d or 0)
def start(cmd):
    if os.path.exists(pf): os.remove(pf)
    p=subprocess.Popen(cmd,cwd=D,env=env,stdin=subprocess.DEVNULL,stdout=open(LOG,'wb'),stderr=subprocess.STDOUT,start_new_session=True)
    while not (os.path.exists(pf) and open(pf).read().strip()):
        if p.poll() is not None: sys.exit('no start: '+open(LOG).read()[-900:])
        time.sleep(.05)
    time.sleep(2); return p
def show(what,v,unit='MB'): print('%-66s %s  median %.1f %s'%(what,' '.join('%.1f'%x for x in v),st.median(v),unit),flush=True)
def group(p,rows): return [r for r in rows if int(r[1])==p.pid]        # the start has a process group of its own; the keeper leaves it
def stop(p):
    try: os.killpg(p.pid,signal.SIGKILL)
    except ProcessLookupError: pass
    p.wait()
for name,cmd in (('lein repl :headless: lein and the project JVM together',['lein','repl',':headless']),('fastlein repl :headless: the project JVM',[W+'/bin/fastlein','repl',':headless'])):
    v,k,c=[],[],[]
    for i in range(N):
        keepers=lambda: [r for r in ps() if W+'/bin/leinlaunch' in r[4] and 'java' not in r[4].split()[0]]
        before={r[0] for r in keepers()}; p=start(cmd); rows=ps(); v.append(sum(int(r[2]) for r in group(p,rows))/1024)
        if 'fastlein' in name:
            if 'from source' in open(LOG,errors='replace').read(): sys.exit('not an exact image start: '+LOG)
            time.sleep(10)          # the keeper has looked at all files by then
            kp=[r for r in keepers() if int(r[0])!=p.pid and r[0] not in before]        # one of an earlier REPL may still be at its last look
            assert len(kp)==1,kp
            a=time.time(); time.sleep(60); q=[r for r in ps() if r[0]==kp[0][0]][0]
            k.append(int(q[2])/1024); c.append(1000*(secs(q[3])-secs(kp[0][3]))/(time.time()-a))
        stop(p)
    show(name+', resident',v)
    if k: show('the keeper behind a REPL, resident',k); show('the keeper, CPU time while nothing changes (ps counts in steps of 1 s on Linux)',c,'ms per s')
time.sleep(3)
plan=subprocess.run([W+'/bin/leinlaunch','plan','repl',':headless'],cwd=D,env=dict(env,LEINLAUNCH_CACHE=W+'/cache/plans'),capture_output=True,text=True).stdout.strip(); m=[]
for i in range(N):
    t=W+'/memory-cache'; shutil.rmtree(t,ignore_errors=True)
    r,w=os.pipe(); pid=os.fork()
    if pid==0:
        os.chdir(D); p=subprocess.run([W+'/bin/img/bin/clj-image','build',plan,t],env=env,stdout=open(LOG,'wb'),stderr=subprocess.STDOUT)
        x=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss; os.write(w,b'%d %d'%(p.returncode,x)); os._exit(0)
    os.waitpid(pid,0); rc,x=map(int,os.read(r,99).split()); assert rc==0,LOG
    m.append(x/(1<<20 if sys.platform=='darwin' else 1<<10)); shutil.rmtree(t,ignore_errors=True)
show('a build of the whole image, largest process, resident',m)
