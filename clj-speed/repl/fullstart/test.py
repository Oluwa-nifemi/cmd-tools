#!/usr/bin/env python3
"""Correctness of the image start: every case starts the same files twice, from the image and from source, and compares
what the two REPLs contain. usage: test.py LEINLAUNCH CLJ-IMAGE PROJECT   (a git checkout of the small fixture whose image
is built; the project's files are changed and restored). Uses CLJ_IMAGE_CACHE, LEINLAUNCH_CACHE and LEIN_HOME as set."""
import sys,os,subprocess,time,signal,re,socket
sys.path.insert(0,os.path.join(os.path.dirname(os.path.abspath(__file__)),'../bench'))
LL,CI,P=[os.path.abspath(x) for x in sys.argv[1:4]]; ok=bad=0
def enc(o):
    if isinstance(o,dict): return b'd'+b''.join(enc(k)+enc(v) for k,v in sorted(o.items()))+b'e'
    b=o.encode(); return b'%d:%s'%(len(b),b)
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
class Repl:
    def __init__(s,image,d=P,build=False):
        s.d=d; pf=d+'/.nrepl-port'
        if os.path.exists(pf): os.remove(pf)
        e=dict(os.environ)
        if build: e.pop('LEINLAUNCH_NO_BUILD',None)
        else: e['LEINLAUNCH_NO_BUILD']='1'
        e.pop('LEINLAUNCH_EXEC',None)
        e.pop('LEINLAUNCH_IMAGE_TOOL',None); e['LEINLAUNCH_IMAGE_HOME']=os.environ['CLJ_IMAGE_CACHE']
        if image: e['LEINLAUNCH_IMAGE_TOOL']=CI
        s.logf='/tmp/fs-test-%d.log'%os.getpid(); s.p=subprocess.Popen([LL,'repl',':headless'],cwd=d,env=e,stdin=subprocess.DEVNULL,stdout=open(s.logf,'wb'),stderr=subprocess.STDOUT,start_new_session=True)
        t=time.time()
        while not (os.path.exists(pf) and open(pf).read().strip()):
            if s.p.poll() is not None or time.time()-t>200: s.close(); raise Exception('no start: '+open(s.logf).read()[-1500:])
            time.sleep(.02)
        s.c=socket.create_connection(('127.0.0.1',int(open(pf).read()))); s.c.settimeout(120); s.f=s.c.makefile('rb'); s.sess=s.op({'op':'clone'})[0]['new-session']
    def op(s,m):
        s.c.sendall(enc(dict(m,id='1'))); r=[]
        while True:
            x=dec(s.f); r.append(x)
            if 'done' in x.get('status',[]): return r
    def ev(s,code):
        r=s.op({'op':'eval','code':code,'session':s.sess}); v=[x['value'] for x in r if 'value' in x]; e=''.join(x.get('err','') for x in r)
        return v[-1] if v else 'ERR '+e.strip().split('\n')[0]
    def log(s): return open(s.logf).read()
    def close(s):
        try: os.killpg(s.p.pid,signal.SIGKILL)
        except ProcessLookupError: pass
        s.p.wait()
def check(name,a,b=True):
    global ok,bad
    if a==b: ok+=1; print('ok  ',name,flush=True)
    elif len(str(a))>600 and len(str(b))>600:
        x,y=[set(str(z).split(' ')) for z in (a,b)]; bad+=1; print('FAIL',name,'\n   only in the image start :',' '.join(sorted(x-y))[:1500],'\n   only in the source start:',' '.join(sorted(y-x))[:1500],flush=True)
    else: bad+=1; print('FAIL',name,'\n   image :',str(a)[:600],'\n   source:',str(b)[:600],flush=True)
def f(ns): return P+'/src/'+ns.replace('.','/').replace('-','_')+'.clj'
def edit(ns,old,new):
    t=open(f(ns)).read(); assert t.count(old)>=1,(ns,old); open(f(ns),'w').write(t.replace(old,new,1))
def restore(): subprocess.run('git checkout -q . && git clean -qfd src dev resources',shell=True,cwd=P,check=True)
restore()
import glob
srcs={}
for x in sorted(glob.glob(P+'/src/acme/*/*.clj')): srcs[re.search(r'\(ns (\S+)',open(x).read()).group(1)]=open(x).read()
macro=next(n for n in srcs if 'defmacro with-ctx' in srcs[n] and sum(n+' ' in t for t in srcs.values())>1)
proto=next(n for n in srcs if 'defprotocol' in srcs[n] and any('/Store' in t and n+' ' in t for m,t in srcs.items() if m!=n))
multi=next(n for n in srcs if 'defmulti handle' in srcs[n] and any('/handle ::ev' in t and n+' ' in t for t in srcs.values()))
used=lambda n:[m for m,t in srcs.items() if re.search(r'\['+re.escape(n)+r' :as',t)]
leaf=next(n for n in reversed(srcs) if not used(n)); mn=re.search('with-ctx(\\d+)',srcs[macro]).group(1); pn=re.search('defprotocol Store(\\d+)',srcs[proto]).group(1)
# proxy expansion interns an unbound var named after the proxy class; compiled code does not expand, so it has none
VARS='''(let [ig #{:file :line :column :arglists :doc :macro :private :dynamic :name :tag :inline :declared :protocol :const}]
 (hash (vec (for [n (sort-by ns-name (all-ns)) :when (not (re-find #"^nrepl|^cider" (str n)))
   [s v] (sort-by key (ns-interns n)) :when (not (re-find #"\.proxy\$" (str s))) :let [m (meta v)]] [(str v) (:line m) (:column m) (:file m) (clojure.string/replace (str (:arglists m)) #"[0-9]+" "") (:doc m) (boolean (:macro m)) (boolean (:private m)) (bound? v) (boolean (fn? (when-not (:macro m) @v)))]))))'''
SHOW={'libs':"(pr-str (sort (map str (loaded-libs))))",'namespaces':"(pr-str (sort (map (comp str ns-name) (all-ns))))",'vars, metadata, files and lines':VARS,
 'aliases and refers':'(hash (vec (for [n (sort-by ns-name (all-ns)) :when (re-find #"^(acme|user)" (str n))] [(str n) (sort (map (fn [[a b]] (str a b)) (ns-aliases n))) (sort (map (fn [[a b]] (str a b)) (ns-refers n)))])))',
 'multimethods':"(pr-str (sort (for [n (all-ns) :when (re-find #\"^acme\" (str n)) [s v] (ns-interns n) :when (instance? clojure.lang.MultiFn @v)] [(str v) (sort (map str (keys (methods @v))))])))",
 'protocol implementers':"(pr-str (sort (for [n (all-ns) :when (re-find #\"^acme\" (str n)) [s v] (ns-interns n) :when (:on-interface (when (map? @v) @v))] [(str v) (sort (map str (keys (:impls @v))))])))",
 'primitive arithmetic and macros made by def':"(pr-str [acme.prim/checked (:macro (meta #'acme.prim/alias-of-when)) (acme.prim/alias-of-when true 1 2)])",
 'clj-reload: what it knows of the files':"(let [s @@(resolve 'clj-reload.core/*state)] (str (count (:files s)) \" \" (hash (sort (map (fn [[f m]] (str f (into (sorted-map) (select-keys m [:namespaces :modified])))) (:files s)))) \" \" (hash (sort (map (fn [[n m]] (str n (into (sorted-map) (dissoc m :ns-files)))) (:namespaces s))))))",
 'specs':"(hash (sort (map str (keys (clojure.spec.alpha/registry)))))",'hierarchy':"(pr-str (sort (map str (:parents @#'clojure.core/global-hierarchy))))",
 'compiler vars':"(pr-str [*warn-on-reflection* *unchecked-math* (str *ns*) *compile-files* *assert* *data-readers*])",'class path':'(System/getProperty "java.class.path")','resource order':'(str (clojure.java.io/resource "logback.xml"))','working directory':'(System/getProperty "user.dir")',
 'stack trace names file and line':"(pr-str (try (%s/%s 1 {:mode :nope}) (catch Throwable e (take 3 (filter #(re-find #\"acme\" (str %%)) (map str (.getStackTrace e)))))))"%(leaf,next((m.group(1) for m in re.finditer(r'\(defn (\S+)[^\0]*?(?=\n\(defn|\Z)',srcs[leaf]) if '(case (:mode opts)' in m.group(0)),'state'))}
def both(name,probes,after=None):
    r=[]
    for image in (True,False):
        s=Repl(image)
        try:
            o={k:s.ev(v) for k,v in probes.items()}
            if after: o.update(after(s))
            if image: units=globals()['units'](s)
            r.append(o)
        finally: s.close()
    print('--',name,'::',units,flush=True)
    for k in r[0]: check(name+': '+k,r[0][k],r[1][k])
    return r[0],units
def git(*a): subprocess.run(('git','-c','user.name=x','-c','user.email=x@x')+a,cwd=P,check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
def old_times():
    "Every project file gets the same old timestamp: whoever trusts timestamps sees no change, or thinks classes are newer."
    for d in ('src','dev','resources'):
        for r,_,fs in os.walk(P+'/'+d):
            for x in fs: os.utime(r+'/'+x,(1e9,1e9))
def units(s): return (re.findall(r'clj-image: .*|leinlaunch: .*now load.*|leinlaunch: .*loading from source.*',s.log()) or ['all from image'])[0]
def branches():
    "The image is built from the first branch. Switch to another branch and back, with old timestamps."
    home=subprocess.run(['git','rev-parse','--abbrev-ref','HEAD'],cwd=P,capture_output=True,text=True).stdout.strip()
    dep=next(m for m in used(macro) if 'with-ctx'+mn in srcs[m]); al=re.search(r'\((d\d+)/with-ctx'+mn,srcs[dep]).group(1)
    PR={'leaf':"(str (:region @#'%s/defaults))"%leaf,'macro expanded in a dependent':"(pr-str (:branch (%s/op-%s 1 2)))"%(dep,al),'only on the other branch':"(try (require 'acme.only-there) (str @(resolve 'acme.only-there/x)) (catch java.io.FileNotFoundException e \"absent\"))",'vars':VARS}
    git('checkout','-q','-B','fs-other'); edit(leaf,':region "eu-',':region "OTHER-'); edit(macro,'{:ns '+str(int(mn)),'{:branch :other :ns '+str(int(mn))); open(P+'/src/acme/only_there.clj','w').write('(ns acme.only-there)\n(def x 7)\n')
    git('add','-A'); git('commit','-qm','other')
    try:
        old_times(); r,u=both('other branch, old timestamps',PR); check('other branch: its own code runs',('OTHER' in r['leaf'],r['macro expanded in a dependent'],r['only on the other branch']),(True,'":other"','"7"'))
        git('checkout','-q',home); old_times(); r,u=both('back on the first branch, old timestamps',PR); check('back: the first branch\'s code runs',('OTHER' in r['leaf'],r['macro expanded in a dependent'],r['only on the other branch']),(False,'"nil"','"absent"')); check('back: everything from the image',u,'all from image')
    finally: git('checkout','-qf',home); git('branch','-qD','fs-other')
def images(): return set(glob.glob(os.environ['CLJ_IMAGE_CACHE']+'/images/*/gen-*/meta'))
def rebuild(dep,al):
    "A start that loads much from source builds an image for that content in the background; the old one stays usable."
    q="(pr-str (:edited (%s/op-%s 1 2)))"%(dep,al); n=images()
    edit(macro,'{:ns '+str(int(mn)),'{:edited true :ns '+str(int(mn))); s=Repl(True,build=True); check('rebuild: first start after a macro edit is right',s.ev(q),'"true"'); s.close()
    t=time.time()
    while images()==n and time.time()-t<240: time.sleep(.5)
    check('rebuild: a second image appears, the first stays',len(images()),len(n)+1)
    s=Repl(True); check('rebuild: all units from the new image',units(s),'all from image'); check('rebuild: new macro code',s.ev(q),'"true"'); s.close()
    restore(); s=Repl(True); check('rebuild: undone edit starts from the first image',units(s),'all from image')
    if units(s)!='all from image':      # what the choice was made from
        h=os.environ['CLJ_IMAGE_CACHE']; print(subprocess.run('git status --short; git ls-files -s | head -3; for g in images/*/gen-*; do ls -la --time-style=full-iso $g/meta $g/failed; wc -l $g/manifest; sort $g/manifest | cksum; done; ls -R starts by-state; tail -5 keeper.log'.replace('images/*',h+'/images/*').replace('starts by-state',h+'/starts '+h+'/by-state').replace('keeper.log',h+'/keeper.log'),shell=True,cwd=P,capture_output=True,text=True).stdout[-3000:])
    check('rebuild: old macro code',s.ev(q),'"nil"'); s.close()
def dependency():
    "A dependency's version, and then its jar's content, change under an existing image. The library has a macro."
    import zipfile,shutil
    M=os.path.expanduser('~/.m2/repository/fs-test-demolib'); J=lambda v:'%s/demolib/%s/demolib-%s.jar'%(M,v,v)
    def lib(v,text):
        os.makedirs(os.path.dirname(J(v)),exist_ok=True); open(J(v)[:-3]+'pom','w').write('<project><modelVersion>4.0.0</modelVersion><groupId>fs-test-demolib</groupId><artifactId>demolib</artifactId><version>%s</version></project>'%v)
        with zipfile.ZipFile(J(v)+'.new','w') as z: z.writestr(zipfile.ZipInfo('demolib/core.clj',(2001,1,1,0,0,0)),'(ns demolib.core)\n(defmacro ver [] "%s")\n(defn fver [] "%s")\n'%(text,text))
        os.replace(J(v)+'.new',J(v)); os.utime(J(v),(1e9,1e9))
    pj=open(P+'/project.clj').read()
    def use(v): open(P+'/project.clj','w').write(pj.replace(':dependencies [',':dependencies [[fs-test-demolib/demolib "%s"] '%v,1))
    q="(pr-str [(acme.usesdep/m) (demolib.core/fver)])"
    def built(): subprocess.run([CI,'build',subprocess.run([LL,'plan','repl',':headless'],cwd=P,capture_output=True,text=True).stdout.strip()],cwd=P,check=True,stderr=subprocess.DEVNULL)
    def seen(name,want,image=None):
        s=Repl(True); u,l=units(s),s.log(); check(name,s.ev(q),'"[\\"%s\\" \\"%s\\"]"'%(want,want)); s.close()
        if image: check(name+' (all from image)',(u,'no image' in l,'miss' in l),('all from image',False,False))
    try:
        lib('1.0','one'); lib('2.0','two')
        open(P+'/src/acme/usesdep.clj','w').write('(ns acme.usesdep (:require [demolib.core :as l]))\n(defn m [] (l/ver))\n'); u0=open(P+'/dev/user.clj').read(); open(P+'/dev/user.clj','w').write(u0.replace('(:require\n','(:require\n   [acme.usesdep]\n',1))
        use('1.0'); seen('dependency 1.0, no image yet','one'); built(); seen('dependency 1.0 from the image','one',True)
        use('2.0'); seen('dependency changed to 2.0','two'); built(); seen('dependency 2.0 from the image','two',True)
        use('1.0'); seen('dependency back to 1.0','one',True)
        lib('1.0','ONE'); seen('jar replaced, same version, size and time','ONE')
    finally: shutil.rmtree(M,ignore_errors=True); restore(); git('checkout','-q','project.clj')
def main():
    s=Repl(True); d=s.op({'op':'describe'})[0]; s.close(); s=Repl(False); d2=s.op({'op':'describe'})[0]; s.close(); check('nREPL ops',sorted(d['ops']),sorted(d2['ops']))
    _,u=both('unchanged',SHOW); check('unchanged: everything from the image',u,'all from image')
    edit(leaf,':region "eu-',':region "EDITED-'); r,u=both('leaf edit',{'new value':"(str (:region @#'%s/defaults))"%leaf,'libs':SHOW['libs'],'vars':VARS}); check('leaf edit: new code runs','EDITED' in r['new value']); restore()
    dep=next(m for m in used(macro) if 'with-ctx'+mn in srcs[m]); al=re.search(r'\((d\d+)/with-ctx'+mn,srcs[dep]).group(1)
    edit(macro,'{:ns '+str(int(mn)),'{:edited true :ns '+str(int(mn))); r,u=both('macro edit',{'user of the macro':"(pr-str (:edited (%s/op-%s 1 2)))"%(dep,al),'vars':VARS}); check('macro edit: dependents recompiled',r['user of the macro'],'"true"'); restore()
    edit(proto,'(close-it [this])','(close-it [this])\n  (added [this])'); r,u=both('protocol edit',{'method':"(pr-str (contains? (:sigs %s/Store%s) :added))"%(proto,pn),'record implements it':"(pr-str (satisfies? %s/Store%s (%s/mem-store {})))"%(proto,pn,proto),'works':"(pr-str (%s/save-one! (%s/mem-store {}) {:id 7}))"%(proto,proto),'vars':VARS}); restore()
    gone=leaf; os.remove(f(gone)); u0=open(P+'/dev/user.clj').read(); open(P+'/dev/user.clj','w').write(u0.replace('   [%s]\n'%gone,''))
    both('deleted namespace',{'not loaded':"(str (find-ns '%s))"%gone,'require fails':"(try (require '%s) \"LOADED\" (catch java.io.FileNotFoundException e (.getMessage e)))"%gone,'libs':SHOW['libs']}); restore()
    open(P+'/src/acme/fresh.clj','w').write('(ns acme.fresh)\n(def x 41)\n'); both('added namespace',{'require':"(do (require 'acme.fresh) @(resolve 'acme.fresh/x))"}); restore()
    edit(leaf,'(ns ','(ns ^:broken '); edit(leaf,'(defonce state','(def oops (nosuchfn 1))\n(defonce state')
    e=[]
    for i in (True,False):
        try: s=Repl(i); e.append('started '+s.ev("(str (find-ns '%s))"%leaf)); s.close()
        except Exception as x: e.append(re.findall(r'nosuchfn[^\n]*|compiling at \([^)]*\)',str(x))[:2])
    check('compile error is reported the same way',e[0],e[1]); restore()
    def dev(s):
        o={}
        try:
            edit(leaf,':region "eu-',':region "RELOADED-'); o[':reload']=s.ev("(do (require '%s :reload) (:region @#'%s/defaults))"%(leaf,leaf)); check(':reload sees the edit','RELOADED' in o[':reload'])
            o['old macro before']=s.ev("(pr-str (:edited (%s/op-%s 1 2)))"%(dep,al))
            edit(macro,'{:ns '+str(int(mn)),'{:edited true :ns '+str(int(mn))); o['macro :reload']=s.ev("(do (require '%s :reload) (require '%s :reload) (pr-str (:edited (%s/op-%s 1 2))))"%(macro,dep,dep,al)); check('macro :reload works',o['macro :reload'],'"true"')
            o['record identity']=s.ev("(def old-rec (%s/mem-store {}))"%proto); o['protocol :reload']=s.ev("(do (require '%s :reload) (pr-str [(satisfies? %s/Store%s (%s/mem-store {})) (satisfies? %s/Store%s old-rec) (= (class old-rec) (class (%s/mem-store {})))]))"%(proto,proto,pn,proto,proto,pn,proto))
            o['with-redefs']=s.ev("(let [v (first (filter #(fn? @%%) (vals (ns-interns '%s))))] (with-redefs-fn {v (constantly :r)} (fn [] (v 1 2))))"%leaf)
            o['clj-reload init']=s.ev("(do (require 'clj-reload.core) (clj-reload.core/init {:dirs [\"src\"]}) :ok)")
            edit(multi,'(defmethod handle :created [ev & _] (assoc ev :ok true))','(defmethod handle :created [ev & _] (assoc ev :ok :new))'); time.sleep(1.1); os.utime(f(multi))
            o['clj-reload']=s.ev("(let [r (clj-reload.core/reload {:log-fn nil})] (pr-str [(count (:loaded r)) (:ok (@(resolve '%s/handle) {:type :created}))]))"%multi); check('clj-reload runs the new method',o['clj-reload'].endswith(' :new]"'))
            o['after clj-reload']=s.ev(VARS)
        finally: restore()
        return o
    both('development after start',{},dev)
    branches(); rebuild(dep,al); dependency()
    print('%d ok, %d failed'%(ok,bad)); sys.exit(bad>0)
try: main()
finally: restore()
