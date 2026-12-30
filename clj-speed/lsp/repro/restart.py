"""restart.py CMD|JAR: how many files does the next start analyze again after a session, and are its warnings right? Invented project of 300 files.

Each case is one session and the start after it. The warnings of that start are compared with a start without caches."""
import sys,os,json,subprocess,threading,time,tempfile,shutil,glob,re
srv=os.path.abspath(sys.argv[1]); only=sys.argv[2:]
def project():
    P=os.path.realpath(tempfile.mkdtemp()); os.makedirs(P+'/src/p'); os.makedirs(P+'/.lsp')
    open(P+'/.lsp/config.edn','w').write('{:project-specs [] :source-paths ["src"]}')
    open(P+'/src/p/base.clj','w').write('(ns p.base)\n(defn used [a] a)\n(defn rare [a] a)\n')
    for i in range(299): open(P+'/src/p/f%d.clj'%i,'w').write('(ns p.f%d (:require [p.base :as b]%s))\n(defn go [x] (b/used x))\n'%(i,' [p.f%d :as o]'%(i-1) if i%10 else '')+('(defn on [] (o/go 1))\n' if i%10 else '')+('(defn seldom [] (b/rare 1))\n' if i<3 else ''))
    return P
class S:
    def __init__(s,P,xdg):
        s.P=P; s.tmp=tempfile.mkdtemp(); s.diag={}; s.ans={}; s.n=0; s.v={}
        env=dict(os.environ,XDG_CACHE_HOME=xdg,JAVA_TOOL_OPTIONS=os.environ.get('JAVA_TOOL_OPTIONS','')+' -Xmx1g -Djava.io.tmpdir='+s.tmp)
        s.p=subprocess.Popen(['java','-jar',srv] if srv.endswith('.jar') else [srv],cwd=P,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        threading.Thread(target=s.rd,daemon=True).start(); s.req('initialize',{'rootUri':'file://'+P,'capabilities':{}}); s.tx('initialized',{}); s.idle()
    def cpu(s): x=open('/proc/%d/stat'%s.p.pid).read().rsplit(')',1)[1].split(); return (int(x[11])+int(x[12]))/100
    def idle(s):
        if not os.path.exists('/proc'): time.sleep(12); return
        c=s.cpu(); q=0
        while q<6: time.sleep(.5); n=s.cpu(); q=q+1 if n-c<.06 else 0; c=n
    def tx(s,m,q,i=None):
        o={'jsonrpc':'2.0','method':m,'params':q}
        if i: o['id']=i
        b=json.dumps(o).encode(); s.p.stdin.write(b'Content-Length: %d\r\n\r\n'%len(b)+b); s.p.stdin.flush()
    def req(s,m,q,to=120):
        s.n+=1; i=s.n; s.tx(m,q,i); t=time.time()
        while i not in s.ans and time.time()-t<to: time.sleep(.02)
        return s.ans.get(i)
    def rd(s):
        while True:
            n=0
            while True:
                l=s.p.stdout.readline()
                if not l: return
                if l==b'\r\n': break
                if l.lower().startswith(b'content-length'): n=int(l.split(b':')[1])
            m=json.loads(s.p.stdout.read(n))
            if m.get('method')=='textDocument/publishDiagnostics': s.diag[m['params']['uri'].split('/')[-1]]=sorted(d['message'] for d in m['params']['diagnostics'])
            elif 'id' in m and 'method' not in m: s.ans[m['id']]=m
    def uri(s,f): return 'file://'+s.P+'/src/p/'+f
    def read(s,f): return open(s.P+'/src/p/'+f).read()
    def open(s,f): s.v[f]=1; s.tx('textDocument/didOpen',{'textDocument':{'uri':s.uri(f),'languageId':'clojure','version':1,'text':s.read(f)}})
    def change(s,f,t):
        if f not in s.v: s.open(f)
        s.v[f]+=1; s.tx('textDocument/didChange',{'textDocument':{'uri':s.uri(f),'version':s.v[f]},'contentChanges':[{'text':t}]})
    def close(s,f): s.tx('textDocument/didClose',{'textDocument':{'uri':s.uri(f)}}); s.v.pop(f)
    def save(s,f,t):
        s.change(f,t); open(s.P+'/src/p/'+f,'w').write(t); s.tx('textDocument/didSave',{'textDocument':{'uri':s.uri(f)}})
        s.tx('workspace/didChangeWatchedFiles',{'changes':[{'uri':s.uri(f),'type':2}]})
    def stop(s,how='exit'):
        if how=='exit': s.req('shutdown',None,20); s.tx('exit',None)
        else: s.p.kill()
        try: s.p.wait(20)
        except Exception: s.p.kill()
        x=''.join(open(f,errors='replace').read() for f in glob.glob(s.tmp+'/clojure-lsp*.out')); shutil.rmtree(s.tmp,ignore_errors=True); return x
two=lambda t:t.replace('(defn used [a] a)','(defn used [a b] [a b])'); rare=lambda t:t.replace('(defn rare [a] a)','(defn rare [a b] [a b])')
def looked(s): [s.open('f%d.clj'%i) for i in range(100)]
def undone(s):
    t=s.read('base.clj'); s.change('base.clj',two(t)); s.idle(); s.change('base.clj',t); s.idle(); u=s.read('f7.clj'); s.save('f7.clj',u+'\n'); s.idle(); s.save('f7.clj',u)
def saved(s): t=s.read('base.clj'); s.save('base.clj',two(t))
def workday(s):
    for i in range(0,100,10): t=s.read('f%d.clj'%i); s.save('f%d.clj'%i,t+'(defn more [] 1)\n'); s.idle()
def unsaved(s): t=s.read('base.clj'); s.change('base.clj',rare(t)); s.idle(); s.save('f50.clj',s.read('f50.clj')+'(defn more [] 1)\n')
def closed(s): unsaved(s); s.idle(); s.close('base.clj'); s.save('f60.clj',s.read('f60.clj')+'(defn more [] 1)\n')
def both(s): t=s.read('base.clj'); s.change('base.clj',rare(t)); s.idle(); s.save('f1.clj',s.read('f1.clj')+'(defn more [] (b/rare 1 2))\n')
cases=[('100 files only opened',looked,20),('a change all files depend on, undone; another file saved and undone',undone,20),('the same change, saved',saved,20),('10 files changed and saved',workday,20),
  ('10 files changed and saved, closed at once',workday,0),('10 files changed and saved, killed after a pause',workday,-20),('an unsaved change; another file saved',unsaved,20),('an unsaved change, its file closed; another file saved',closed,20),('an unsaved change; a file using it saved',both,20)]
seed=tempfile.mkdtemp()+'/xdg'   # the analysis of the JDK, the same for all cases
bad=0
for name,f,pause in cases:
    if only and not any(o in name for o in only): continue
    P=project(); X=P+'/xdg'; os.path.exists(seed) and shutil.copytree(seed,X); s=S(P,X)
    if not os.path.exists(seed): time.sleep(5); s.idle(); shutil.copytree(X,seed,ignore=shutil.ignore_patterns('worktrees'))
    f(s); s.idle(); time.sleep(abs(pause)); s.stop('exit' if pause>=0 else 'kill')
    s=S(P,X); [s.open('f%d.clj'%i) for i in (0,1,2,7,50,60)]; s.open('base.clj'); s.idle(); got=dict(s.diag); n=re.findall(r'Analyzed (\d+) of (\d+) source',s.stop())
    [shutil.rmtree(P+x,ignore_errors=True) for x in ('/.lsp/.cache','/.clj-kondo/.cache','/xdg/clojure-lsp/worktrees')]
    s=S(P,X); [s.open('f%d.clj'%i) for i in (0,1,2,7,50,60)]; s.open('base.clj'); s.idle(); want=dict(s.diag); s.stop(); wrong=[k for k in set(got)|set(want) if got.get(k,[])!=want.get(k,[])]; bad+=bool(wrong)
    print('%-70s next start analyzes %s of %s files, warnings %s'%(name,n[0][0] if n else '?',n[0][1] if n else '?','WRONG in '+str(sorted(wrong)[:5]) if wrong else 'right'),flush=True); shutil.rmtree(P,ignore_errors=True)
print('wrong in',bad)
