"""saveall.py CMD|JAR [ROUNDS]: changes a function and files using it, all open, saves them all and sends the watch event, and looks whether the files using it still have their findings. Invented project.
Waits up to 45 s, so that on a busy machine a late finding is not taken for a lost one. LOAD=8: with 8 processes keeping the cores busy."""
import sys,os,json,subprocess,threading,time,tempfile,shutil
load=[subprocess.Popen([sys.executable,'-c','while True: pass']) for _ in range(int(os.environ.get('LOAD','0')))]
import atexit; atexit.register(lambda:[l.kill() for l in load])
srv=os.path.abspath(sys.argv[1]); N=int(sys.argv[2]) if len(sys.argv)>2 else 10
P=os.path.realpath(tempfile.mkdtemp()); os.makedirs(P+'/src/p'); os.makedirs(P+'/.lsp')
open(P+'/.lsp/config.edn','w').write('{:project-specs [] :source-paths ["src"]}')
pad=''.join('\n(defn pad-%d [{:keys [a b]} c] (let [x (map inc c)] (when (seq x) (str a b (first x)))))'%i for i in range(600))
for i in range(N):
    open(P+'/src/p/e%d.clj'%i,'w').write('(ns p.e%d)\n(defn target [a] a)%s\n'%(i,pad)); open(P+'/src/p/d%d.clj'%i,'w').write('(ns p.d%d (:require [p.e%d :as e]))\n(defn use-it [] (e/target 1))\n'%(i,i))
    for j in range(6): open(P+'/src/p/d%d_%d.clj'%(i,j),'w').write('(ns p.d%d-%d (:require [p.e%d :as e]))\n(defn use-it [] (e/target 1))%s\n'%(i,j,i,pad if j%2 else ''))
env=dict(os.environ,XDG_CACHE_HOME=P+'/xdg'); cmd=['java','-Xmx2g','-jar',srv] if srv.endswith('.jar') else [srv]
p=subprocess.Popen(cmd,cwd=P,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL); diag={}; ans={}
def tx(m,q,i=None):
    o={'jsonrpc':'2.0','method':m,'params':q}
    if i: o['id']=i
    b=json.dumps(o).encode(); p.stdin.write(b'Content-Length: %d\r\n\r\n'%len(b)+b); p.stdin.flush()
def rd():
    while True:
        n=0
        while True:
            l=p.stdout.readline()
            if not l: return
            if l==b'\r\n': break
            if l.lower().startswith(b'content-length'): n=int(l.split(b':')[1])
        m=json.loads(p.stdout.read(n))
        if m.get('method')=='textDocument/publishDiagnostics': diag[m['params']['uri'].split('/')[-1]]=[d['message'] for d in m['params']['diagnostics']]
        elif 'id' in m and 'method' not in m: ans[m['id']]=m
threading.Thread(target=rd,daemon=True).start(); U=lambda f:'file://'+P+'/src/p/'+f
tx('initialize',{'rootUri':'file://'+P,'capabilities':{}},1)
while 1 not in ans: time.sleep(.1)
tx('initialized',{}); time.sleep(6); bad=slow=0
def there(): return [d for d in ds if any('is called with 1 arg' in m for m in diag.get(d,[]))]
def change(f,v,t): tx('textDocument/didChange',{'textDocument':{'uri':U(f),'version':v},'contentChanges':[{'text':t}]})
def op(f): t=open(P+'/src/p/'+f).read(); tx('textDocument/didOpen',{'textDocument':{'uri':U(f),'languageId':'clojure','version':1,'text':t}}); return t
for i in range(N):
    e='e%d.clj'%i; ds=['d%d_%d.clj'%(i,j) for j in range(6)]; [op(d) for d in ds[:4]]; t=op(e); time.sleep(4)
    x=t.replace('(defn target [a] a)','(defn target [a b] [a b])'); change(e,2,x); open(P+'/src/p/'+e,'w').write(x)
    ch=[e]
    for d in ds[:4]: y=open(P+'/src/p/'+d).read()+'(defn more [] 1)\n'; change(d,2,y); open(P+'/src/p/'+d,'w').write(y); ch.append(d)
    for f in ch: tx('textDocument/didSave',{'textDocument':{'uri':U(f)}})
    tx('workspace/didChangeWatchedFiles',{'changes':[{'uri':U(f),'type':2} for f in ch]}); s0=time.time(); seen={}
    # at least 6 s, so that a finding which comes and then goes is noticed, at most 45 s: late is slow, never is lost
    while time.time()-s0<6 or (len(there())<len(ds) and time.time()-s0<45):
        for d in there(): seen.setdefault(d,round(time.time()-s0,1))
        time.sleep(.1)
    time.sleep(3); m=[d for d in ds if d not in there()]; gone=[d for d in m if d in seen]; bad+=bool(m); slow+=not m and max(seen.values())>6
    print(i,'missing in',m,'(shown, then gone: %s)'%gone if gone else '','- all there after %.1f s'%max(seen.values()) if not m else '',flush=True)
print('late, after more than 6 s: %d of %d'%(slow,N))
print('missing in',bad,'of',N); tx('shutdown',None,99); time.sleep(1); tx('exit',None); time.sleep(1); p.kill(); shutil.rmtree(P,ignore_errors=True)
