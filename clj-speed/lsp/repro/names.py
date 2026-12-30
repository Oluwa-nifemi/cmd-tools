"""names.py CMD|JAR REFERENCE: namespaces named like paths: JavaScript files as in shadow-cljs ("/components/Bar/Bar", "../far", "@scope/pkg$default"), names with / * ?, in the
project and in a jar. Starts CMD on an invented project from nothing, again with its caches, after a change while stopped, and after an edit; each compared with REFERENCE from nothing."""
import sys,os,json,subprocess,threading,time,tempfile,shutil,zipfile
new,ref=[os.path.abspath(x) for x in sys.argv[1:3]]; T=os.path.realpath(tempfile.mkdtemp()); P=T+'/p'; bad=0
JS=['/components/Bar/Bar','react','react$default','@scope/pkg','@scope/pkg/sub$a.b','./near','../far','../../../../../../../../../../far','..','.','/','','lib/with space','https://esm.sh/x@1?dev','C:\\\\a:b*','node:fs','goog:goog.math','a.b.c','$','x'*300]
req=lambda js:'\n            '.join('["%s" :as j%d]'%(j,i) for i,j in enumerate(js)); use=' '.join('j%d/a'%i for i in range(len(JS)))
F={'.lsp/config.edn':'{:project-specs [{:project-path "deps.edn" :classpath-cmd ["cat" "cp.txt"]}] :source-paths ["src"]}','deps.edn':'{}','cp.txt':'src:'+T+'/lib.jar',
 'src/app/util.cljs':'(ns app.util)\n(defn add [a b] (+ a b))\n',
 'src/app/core.cljs':'(ns app.core\n  (:require ["/components/Bar/Bar" :refer [Bar]]\n            ["react" :as react]\n            [lib.js :as lib]\n            [app.util :as util]))\n(defn run [] [Bar react/a (lib/f 1) (util/add 1 2)])\n',
 'src/app/many.cljs':'(ns app.many\n  (:require '+req(JS)+'\n            [app.util :as util]))\n(defn run [] [%s (util/add 1 2) (undefined-thing)])\n'%use,
 'src/app/both.cljc':'(ns app.both\n  (:require #?(:cljs ["/components/Bar/Bar" :as bar]) [clojure.string :as str]))\n(defn run [] #?(:cljs (bar/a) :clj (str/join [1])))\n',
 'src/app/odd.clj':'(ns app/odd)\n(defn one [a] a)\n','src/app/marks.clj':"(ns app.marks*?!')\n(defn two [a] a)\n",
 'src/app/user.clj':"(ns app.user (:require [app.marks*?!' :as marks] [app/odd :as odd] [lib.str :as l]))\n(marks/two 1)\n(odd/one 1)\n(l/g 1 2)\n"}
J={'lib/js.cljs':'(ns lib.js\n  (:require '+req(JS)+'))\n(defn f [a] [a %s])\n'%use,'lib/str.clj':'(ns lib.str)\n(defn g [a] a)\n','lib/odd.clj':'(ns lib/odd)\n(defn h [a] a)\n','lib/up.clj':'(ns lib.up)\n(in-ns (quote lib/up2))\n(defn k [a] a)\n'}
def fresh():
    shutil.rmtree(P,ignore_errors=True)
    for f,s in F.items(): os.makedirs(os.path.dirname(P+'/'+f),exist_ok=True); open(P+'/'+f,'w').write(s)
with zipfile.ZipFile(T+'/lib.jar','w') as z:
    for f,s in J.items(): z.writestr(f,s)
def session(srv,xdg,edit=None):
    err=tempfile.TemporaryFile(); env=dict(os.environ,XDG_CACHE_HOME=T+'/'+xdg,XDG_CONFIG_HOME=T+'/none')
    p=subprocess.Popen([os.environ.get('JAVA_CMD','java'),'-Xmx1g','-jar',srv] if srv.endswith('.jar') else [srv],cwd=P,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=err); ans={}; diag={}; n=[0]; last=[time.time()]
    def tx(m,q,i=None):
        b=json.dumps(dict({'jsonrpc':'2.0','method':m,'params':q},**({'id':i} if i else {}))).encode()
        try: p.stdin.write(b'Content-Length: %d\r\n\r\n'%len(b)+b); p.stdin.flush()
        except OSError: pass
    def rd():
        while True:
            k=0
            while True:
                l=p.stdout.readline()
                if not l: return
                if l==b'\r\n': break
                if l.lower().startswith(b'content-length'): k=int(l.split(b':')[1])
            m=json.loads(p.stdout.read(k)); last[0]=time.time()
            if m.get('method')=='textDocument/publishDiagnostics': diag[m['params']['uri']]=m['params']['diagnostics']
            elif 'id' in m and 'method' not in m: ans[m['id']]=m
    threading.Thread(target=rd,daemon=True).start()
    def ask(m,q,to=90):
        n[0]+=1; i=n[0]; t=time.time(); tx(m,q,i)
        while i not in ans and time.time()-t<to and p.poll() is None: time.sleep(.02)
        a=ans.get(i,{'error':'no answer, exit code %s'%p.poll()}); return a['error'] if 'error' in a else a.get('result')
    def quiet():
        time.sleep(3)
        while time.time()-last[0]<2: time.sleep(.2)
    A={}; r=ask('initialize',{'rootUri':'file://'+P,'capabilities':{}}); A['initialize']='ok' if isinstance(r,dict) and 'capabilities' in r else r
    if A['initialize']=='ok':
        tx('initialized',{}); src=[f for f in F if f.startswith('src/')]; U=lambda f:'file://'+P+'/'+f; X={f:open(P+'/'+f).read() for f in src}
        for f in src: tx('textDocument/didOpen',{'textDocument':{'uri':U(f),'languageId':'clojure','version':1,'text':X[f]}})
        quiet()
        if edit: f,a,b=edit; X[f]=X[f].replace(a,b); tx('textDocument/didChange',{'textDocument':{'uri':U(f),'version':2},'contentChanges':[{'text':X[f]}]}); quiet()
        for f,w in (('src/app/core.cljs','(util/add'),('src/app/core.cljs','(lib/f'),('src/app/core.cljs','[Bar'),('src/app/core.cljs','react/a'),('src/app/many.cljs','(util/add'),('src/app/many.cljs','j0/a'),('src/app/both.cljc','bar/a'),('src/app/user.clj','marks/two'),('src/app/user.clj','odd/one'),('src/app/user.clj','l/g'),('src/app/util.cljs','add')):
            t=X[f]; i=t.rindex(w)+len(w)-1; q={'textDocument':{'uri':U(f)},'position':{'line':t.count('\n',0,i),'character':i-t.rfind('\n',0,i)-1}}
            for m in ('definition','hover','references'):
                x=ask('textDocument/'+m,dict(q,context={'includeDeclaration':True}) if m=='references' else q); A[m+' '+f+' '+w]=sorted(json.dumps(y,sort_keys=True) for y in x) if isinstance(x,list) else x
        for u,d in diag.items():
            for y in d: A.setdefault('diagnostics '+u[len(P)+8:],[]).append(json.dumps(y,sort_keys=True))
        for k in A:
            if k.startswith('diagnostics'): A[k].sort()
        ask('shutdown',None,20); tx('exit',None)
    try: p.wait(15)
    except Exception: p.kill()
    return A
def check(name,got,want):
    global bad
    if got['initialize']!='ok': bad+=1; print('%-34s DOES NOT START: %s'%(name,str(got['initialize'])[:300]),flush=True); return
    d=[k for k in sorted(set(got)|set(want)) if got.get(k)!=want.get(k)]; bad+=bool(d); print('%-34s %s'%(name,'same, %d answers'%len(want) if not d else 'DIFFERS in '+', '.join(d)),flush=True)
    for k in d[:4]: print('   ',k,'\n      reference:',str(want.get(k))[:600],'\n      new:      ',str(got.get(k))[:600])
def want(edit=None):
    shutil.rmtree(P+'/.lsp/.cache',ignore_errors=True); shutil.rmtree(P+'/.clj-kondo',ignore_errors=True); return session(ref,'ref',edit)
E=('src/app/util.cljs','[a b]','[a b c]')
def change(f,a,b): t=open(P+'/'+f).read(); assert a in t; open(P+'/'+f,'w').write(t.replace(a,b))
fresh(); w=want(); print('reference starts: %s, %d diagnostics'%(w['initialize'],sum(len(v) for k,v in w.items() if k.startswith('diagnostics')))); bad+=w['initialize']!='ok'
we=want(E); fresh(); change('src/app/core.cljs','["react" :as react]','["react" :as react] ["../x/Y" :as y]'); change('src/app/marks.clj','[a]','[a b]'); wc=want()
fresh(); check('from nothing',session(new,'new'),w); check('with its caches',session(new,'new'),w); check('after an edit',session(new,'new',E),we)
change('src/app/core.cljs','["react" :as react]','["react" :as react] ["../x/Y" :as y]'); change('src/app/marks.clj','[a]','[a b]'); check('files changed while stopped',session(new,'new'),wc)
shutil.rmtree(T,ignore_errors=True); print('wrong in',bad)
