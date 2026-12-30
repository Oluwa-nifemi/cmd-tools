#!/usr/bin/env python3
"""How often does a start launch our native program? Linux only (strace). usage: test_launches.py BIN PROJECT
Run after the image of PROJECT exists, with the same LEIN_HOME, LEINLAUNCH_CACHE and so on. Also starts once in a new git worktree."""
import os,re,subprocess,sys,time,signal,shutil,tempfile
B,P=[os.path.realpath(x) for x in sys.argv[1:3]]; bad=[]; T=tempfile.mkdtemp()
def check(n,ok,x=''):
    print('ok  ' if ok else 'FAIL',n,x,flush=True)
    if not ok: bad.append(n)
def start(d,args,pipe=False,env={}):
    log,port,tr=T+'/log',d+'/.nrepl-port',T+'/trace'
    if os.path.exists(port): os.remove(port)
    p=subprocess.Popen(['strace','-f','-qq','-s','300','-e','trace=execve','-o',tr,B+'/fastlein']+args,cwd=d,env=dict(os.environ,**env),stdin=subprocess.PIPE if pipe else subprocess.DEVNULL,stdout=open(log,'w'),stderr=subprocess.STDOUT,start_new_session=True)
    t=time.time()
    while not os.path.exists(port) and p.poll() is None and time.time()-t<240: time.sleep(.1)
    up=os.path.exists(port); time.sleep(1); os.killpg(p.pid,signal.SIGKILL); p.wait()
    runs=[(m.group(1),l) for l in open(tr) if l.rstrip().endswith('= 0') for m in [re.search(r'execve\("([^"]+)", \[(.*?)\]',l)] if m]
    native=[r for r,_ in runs if open(os.path.realpath(r),'rb').read(4)==b'\x7fELF' and not re.match(r'/(usr/)?bin/|/usr/lib/git',os.path.realpath(r)) and '/bin/java' not in r]
    return up,native,[os.path.basename(r) for r,_ in runs],open(log).read()
want=['leinlaunch']
def fresh(n):      # another cache with the same plans and no image
    os.makedirs(T+n); os.symlink(os.environ['FASTLEIN_CACHE']+'/plans',T+n+'/plans'); return {'FASTLEIN_CACHE':T+n}
for name,d,args,pipe in [('restart',P,['repl',':headless'],False),('lein repl with a silent pipe',P,['repl'],True)]:
    up,n,allr,log=start(d,args,pipe); check(name+': the REPL starts',up,log[-300:] if not up else ''); check(name+': one launch of ours',[os.path.basename(x) for x in n]==want,'launched: '+' '.join(allr)); check(name+': from the image','from source' not in log and 'miss' not in log,log[-300:] if 'source' in log else '')
W=P+'-wt'; shutil.rmtree(W,ignore_errors=True); subprocess.run(['git','worktree','prune'],cwd=P); subprocess.run(['git','worktree','add','-q','--detach',W],cwd=P,check=True)
try:
    up,n,allr,log=start(W,['repl',':headless']); check('first start in a new worktree: the REPL starts',up); check('first start in a new worktree: one launch of ours',[os.path.basename(x) for x in n]==want,'launched: '+' '.join(allr)); check('first start in a new worktree: plan reused, from the image','reusing the plan' in log and 'from source' not in log and 'miss' not in log,log[-300:])
    # no image: the build that goes on in the background is part of the same program
    up,n,allr,log=start(P,['repl',':headless'],env=fresh('/c1')); check('no image: the REPL starts from source and says so',up and 'loading from source' in log,log[-200:]); check('no image: one launch of ours, background build included',[os.path.basename(x) for x in n]==want,'launched: '+' '.join(allr))
    # without strace, which would take its children with it. The group is killed before the watcher has begun to build.
    e=dict(os.environ,**fresh('/c2')); port=P+'/.nrepl-port'
    if os.path.exists(port): os.remove(port)
    p=subprocess.Popen([B+'/fastlein','repl',':headless'],cwd=P,env=e,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
    time.sleep(2); os.killpg(p.pid,signal.SIGKILL); p.wait(); seen=False
    for _ in range(100):
        seen=subprocess.run(['pgrep','-f','img.Boot build '+T+'/c2/'],stdout=subprocess.DEVNULL).returncode==0
        if seen: break
        time.sleep(.3)
    check('no image: the background build runs although the REPL group was killed',seen)
finally:
    subprocess.run(['pkill','-f',T]); time.sleep(1); subprocess.run(['git','worktree','remove','--force',W],cwd=P); shutil.rmtree(T,ignore_errors=True)
print('%d failed'%len(bad)); sys.exit(bool(bad))
