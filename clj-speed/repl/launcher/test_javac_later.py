#!/usr/bin/env python3
"""The background lein run that records the javac output: it begins only after the REPL has answered, another start ends it, and what it
makes is there in the end. usage: test_javac_later.py LEINLAUNCH. Needs lein, git, python3; offline with a filled ~/.m2. Linux and macOS."""
import os,sys,subprocess,time,signal,shutil,tempfile,glob
LL=os.path.abspath(sys.argv[1]); T=os.path.realpath(tempfile.mkdtemp(prefix='javac-later.')); P=T+'/main'; ok=bad=0
ENV=dict(os.environ,LEINLAUNCH_CACHE=T+'/plans',LEIN_OFFLINE='1',LEIN_HOME=T+'/lh'); [ENV.pop(k,None) for k in ('LEINLAUNCH_IMAGE_TOOL','LEINLAUNCH_EXEC')]
def check(c,what,more=''):
    global ok,bad
    if c: ok+=1; print('ok  ',what,flush=True)
    else: bad+=1; print('FAIL',what,str(more)[-1500:],flush=True)
def w(f,t): os.makedirs(os.path.dirname(f),exist_ok=True); open(f,'w').write(t)
def runs(): return [l for l in subprocess.run(['ps','-axww','-o','pid=,args='],capture_output=True,text=True).stdout.splitlines() if T in l and 'update-in' in l]
class Start:
    "a start in d; watches until the port file is there: did a background run go on meanwhile?"
    def __init__(s,d):
        s.d=d; s.port=d+'/.nrepl-port'; s.log=T+'/log'; s.seen=[]; os.path.exists(s.port) and os.remove(s.port); t=time.time()
        s.p=subprocess.Popen([LL,'repl',':headless'],cwd=d,env=ENV,stdin=subprocess.DEVNULL,stdout=open(s.log,'w'),stderr=subprocess.STDOUT,start_new_session=True)
        while not (os.path.exists(s.port) and open(s.port).read().strip()) and s.p.poll() is None and time.time()-t<300:
            if time.time()-t>1: s.seen+=runs()
            time.sleep(.1)
        s.up=os.path.exists(s.port); s.text=open(s.log).read()
    def stop(s):
        try: os.killpg(s.p.pid,signal.SIGKILL)
        except ProcessLookupError: pass
        s.p.wait()
def until(f,secs):
    t=time.time()
    while time.time()-t<secs:
        if f(): return True
        time.sleep(.05)
    return False
stored=lambda n: glob.glob(T+'/plans/rel/*/'+n)
try:
    w(P+'/project.clj','(defproject app "0.1.0" :dependencies [[org.clojure/clojure "1.12.7"]] :java-source-paths ["java"] :profiles {:dev {:source-paths ["dev"]}})\n')
    w(P+'/java/app/J.java','package app;\npublic class J { public static int n() { return 1; } }\n'); w(P+'/dev/user.clj','(ns user)\n(Thread/sleep 6000)\n'); w(P+'/.gitignore','target/\n.nrepl-port\n')
    for c in ('init -q','add -A','-c user.name=x -c user.email=x@x commit -qm x'): subprocess.run(['git']+c.split(),cwd=P,check=True)
    subprocess.run(['lein','deps'],cwd=P,env={k:v for k,v in ENV.items() if k!='LEIN_OFFLINE'},capture_output=True)      # what lein itself needs, once
    r=subprocess.run(['lein','javac'],cwd=P,env=ENV,capture_output=True,text=True); check(r.returncode==0,'plain lein compiled the worktree before',r.stderr)
    a=Start(P); check(a.up and 'miss' in a.text,'first start: runs lein',a.text); check(not a.seen,'no background run while the REPL loads',a.seen)
    check(until(runs,40),'the background run begins once the REPL is up')
    b=Start(P); check(b.up,'a second start in the meantime',b.text); check(not b.seen,'it has ended the background run, and no other goes on while it loads',b.seen)
    check(not stored('javac') and not stored('javac-failed'),'an ended run leaves neither output nor a mark of failure',stored('*'))
    # one that still waits must not begin while a later start loads
    c=Start(P); check(c.up and not c.seen,'a third start right after the second: nothing beside it',c.seen)
    check(until(lambda: stored('javac'),240),'the output is recorded in the end',stored('*')); check(until(lambda: not runs(),20) and not stored('javac-build-*') and not stored('javac-failed'),'nothing is left over',stored('*'))
    for s in (a,b,c): s.stop()
    subprocess.run(['git','worktree','add','-q','--detach',T+'/wt'],cwd=P,check=True)
    d=Start(T+'/wt'); check(d.up and 'miss' not in d.text,'a new worktree starts without lein',d.text); d.stop()
finally:
    subprocess.run(['pkill','-9','-f',T],stderr=subprocess.DEVNULL); time.sleep(.5); shutil.rmtree(T,ignore_errors=True)
print('%d ok, %d failed'%(ok,bad)); sys.exit(bad>0)
