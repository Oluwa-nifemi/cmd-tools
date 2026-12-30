"""openboth.py CMD|JAR [ROUNDS]: opens a file and one using it and edits the first at once, so that the second is linted twice at the same time, before and after the edit. Tells a finding which comes late from one that never comes. Invented project."""
import sys,os,json,subprocess,threading,time,tempfile,shutil
srv=os.path.abspath(sys.argv[1]); N=int(sys.argv[2]) if len(sys.argv)>2 else 10
P=os.path.realpath(tempfile.mkdtemp()); os.makedirs(P+'/src/p'); os.makedirs(P+'/.lsp')
open(P+'/.lsp/config.edn','w').write('{:project-specs [] :source-paths ["src"]}')
pad=''.join('\n(defn pad-%d [{:keys [a b]} c] (let [x (map inc c)] (when (seq x) (str a b (first x)))))'%i for i in range(600))
for i in range(N):
    open(P+'/src/p/e%d.clj'%i,'w').write('(ns p.e%d)\n(defn target [a] a)%s\n'%(i,pad)); open(P+'/src/p/d%d.clj'%i,'w').write('(ns p.d%d (:require [p.e%d :as e]))\n(defn use-it [] (e/target 1))%s\n'%(i,i,pad))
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
tx('initialized',{}); time.sleep(6); bad=0
def change(f,v,t): tx('textDocument/didChange',{'textDocument':{'uri':U(f),'version':v},'contentChanges':[{'text':t}]})
def op(f): t=open(P+'/src/p/'+f).read(); tx('textDocument/didOpen',{'textDocument':{'uri':U(f),'languageId':'clojure','version':1,'text':t}}); return t
for i in range(N):
    e='e%d.clj'%i; d='d%d.clj'%i; t=op(e); op(d); time.sleep([0,.02,.05,.1,.2][i%5])
    change(e,2,t.replace('(defn target [a] a)','(defn target [a b] [a b])')); b=time.time()
    has=lambda: any('is called with 1 arg' in m for m in diag.get(d,[]))
    while time.time()-b<15 and not has(): time.sleep(.02)
    # it must also stay
    time.sleep(1.5); ok=has(); bad+=not ok
    if not ok: print(i,'MISSING',flush=True)
print('missing in',bad,'of',N); tx('shutdown',None,99); time.sleep(1); tx('exit',None); time.sleep(1); p.kill(); shutil.rmtree(P,ignore_errors=True)
