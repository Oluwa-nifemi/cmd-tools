"""openwarm.py CMD|JAR [ROUNDS]: like openedit.py, but each round is a warm start, whose background linting (warm-up) works on the opened file, and the edit comes at once, 0.1, 0.4, 1 or 2 s later. Invented project."""
import sys,os,json,subprocess,threading,time,tempfile,shutil
srv=os.path.abspath(sys.argv[1]); N=int(sys.argv[2]) if len(sys.argv)>2 else 10
P=os.path.realpath(tempfile.mkdtemp()); os.makedirs(P+'/src/p'); os.makedirs(P+'/.lsp')
open(P+'/.lsp/config.edn','w').write('{:project-specs [] :source-paths ["src"]}')
pad=''.join('\n(defn pad-%d [{:keys [a b]} c] (let [x (map inc c)] (when (seq x) (str a b (first x)))))'%i for i in range(600))
for i in range(N):
    open(P+'/src/p/e%d.clj'%i,'w').write('(ns p.e%d)\n(defn target [a] a)%s\n'%(i,pad)); open(P+'/src/p/d%d.clj'%i,'w').write('(ns p.d%d (:require [p.e%d :as e]))\n(defn use-it [] (e/target 1))\n'%(i,i))
# so that publishing the findings of all files after the start takes a while
for j in range(400): open(P+'/src/p/w%d.clj'%j,'w').write('(ns p.w%d)\n'%j+''.join('(defn f%d [a] (let [b 1] a))\n'%k for k in range(20)))
env=dict(os.environ,XDG_CACHE_HOME=P+'/xdg'); cmd=['java','-Xmx2g','-jar',srv] if srv.endswith('.jar') else [srv]
diag={}; ans={}
p=None
def tx(m,q,i=None):
    o={'jsonrpc':'2.0','method':m,'params':q}
    if i: o['id']=i
    b=json.dumps(o).encode(); p.stdin.write(b'Content-Length: %d\r\n\r\n'%len(b)+b); p.stdin.flush()
def rd(p):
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
U=lambda f:'file://'+P+'/src/p/'+f
def start():
    global p
    diag.clear(); ans.clear(); p=subprocess.Popen(cmd,cwd=P,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL); threading.Thread(target=rd,args=(p,),daemon=True).start()
    tx('initialize',{'rootUri':'file://'+P,'capabilities':{}},1); t=time.time()
    while 1 not in ans and time.time()-t<120: time.sleep(.01)
    tx('initialized',{})
def stop(): tx('shutdown',None,99); time.sleep(.5); tx('exit',None); p.wait(30)
def there(d):
    """whether the finding comes within 40 s, and after how long: a busy machine is slow, a lost finding never comes"""
    t=time.time()
    while time.time()-t<40:
        if any('is called with 1 arg' in m for m in diag.get(d,[])):
            took=time.time()-t; time.sleep(2)
            # and it has to stay
            if any('is called with 1 arg' in m for m in diag.get(d,[])): return True,took
        time.sleep(.02)
    return False,40
start(); time.sleep(8); stop(); bad=0
def change(f,v,t): tx('textDocument/didChange',{'textDocument':{'uri':U(f),'version':v},'contentChanges':[{'text':t}]})
def op(f): t=open(P+'/src/p/'+f).read(); tx('textDocument/didOpen',{'textDocument':{'uri':U(f),'languageId':'clojure','version':1,'text':t}}); return t
for i in range(N):
    e='e%d.clj'%i; d='d%d.clj'%i; delay=[0,.1,.4,1,2][i%5]; start(); t=op(e); op(d); time.sleep(delay)
    change(e,2,t.replace('(defn target [a] a)','(defn target [a b] [a b])')); ok,after=there(d)
    diag.pop(d,None); change(d,2,open(P+'/src/p/'+d).read()+' '); later,after2=there(d)
    bad+=not (ok and later); print(i,'edit after %.1f s:'%delay,'finding there after %.1f s'%after if ok else 'MISSING','- after an edit of the file using it: '+('there after %.1f s'%after2 if later else 'MISSING'),flush=True); stop()
print('missing in',bad,'of',N); shutil.rmtree(P,ignore_errors=True)
