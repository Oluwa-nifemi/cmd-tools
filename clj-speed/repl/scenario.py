"""What the scenario tests of the package share: a small lein project with an origin in a folder of its own, a REPL client."""
import os,sys,subprocess,time,signal,socket,re,shutil,tempfile
H=os.path.dirname(os.path.abspath(__file__)); T=tempfile.mkdtemp(prefix='fsi.'); HOME=T+'/home'; P=T+'/proj'; bad=[]
R=os.path.expanduser('~')
os.makedirs(HOME+'/bin'); os.symlink(R+'/.m2',HOME+'/.m2')
ENV={k:v for k,v in os.environ.items() if not k.startswith(('LEIN','CLJ','FASTLEIN','JAVA_TOOL'))}
ENV.update(HOME=HOME,LEIN_HOME=HOME+'/.lein',LEIN_OFFLINE='1',LC_CTYPE='C.UTF-8',RUSTUP_HOME=os.environ.get('RUSTUP_HOME',R+'/.rustup'),CARGO_HOME=os.environ.get('CARGO_HOME',R+'/.cargo'),FASTLEIN_PREPARE_WAIT='5',FASTLEIN_QUIET=os.environ.get('QUIET','60'),GIT_CONFIG_GLOBAL='/dev/null')
F=HOME+'/bin/fastlein'; PRE=HOME+'/.local/share/fastlein'; CACHE=HOME+'/.cache/fastlein'
def check(n,ok,x=''):
    print('ok  ' if ok else 'FAIL',n,'' if ok else str(x)[-1500:],flush=True)
    if not ok: bad.append(n)
def sh(c,cwd=T,env=None,t=900): return subprocess.run(['bash','-c',c],cwd=cwd,env=dict(ENV,**(env or {})),capture_output=True,text=True,timeout=t,start_new_session=True)
def enc(o): return b'd'+b''.join(enc(k)+enc(v) for k,v in sorted(o.items()))+b'e' if isinstance(o,dict) else b'%d:%s'%(len(o.encode()),o.encode())
def dec(f):
    c=f.read(1)
    if c==b'i':
        s=b''
        while (x:=f.read(1))!=b'e': s+=x
        return int(s)
    if c in (b'l',b'd'):
        o=[]
        while (x:=dec(f)) is not None: o.append(x)
        return o if c==b'l' else dict(zip(o[::2],o[1::2]))
    if c in (b'e',b''): return None
    while (x:=f.read(1))!=b':': c+=x
    return f.read(int(c)).decode('utf8','replace')
class Repl:
    def __init__(s,d,env=None,cmd=None):
        s.d=d; s.logf=T+'/repl.log'; pf=d+'/.nrepl-port'; t=time.time()
        if os.path.exists(pf): os.remove(pf)
        s.p=subprocess.Popen(cmd or [F,'repl',':headless'],cwd=d,env=dict(ENV,**(env or {})),stdin=subprocess.DEVNULL,stdout=open(s.logf,'wb'),stderr=subprocess.STDOUT,start_new_session=True)
        while not (os.path.exists(pf) and open(pf).read().strip()):
            if s.p.poll() is not None or time.time()-t>300: s.up=False; return
            time.sleep(.05)
        s.up=True; s.c=socket.create_connection(('127.0.0.1',int(open(pf).read()))); s.c.settimeout(120); s.f=s.c.makefile('rb')
    def ev(s,code):
        s.c.sendall(enc({'op':'eval','code':code,'id':'1'})); v=None
        while True:
            m=dec(s.f)
            if 'value' in m: v=m['value']
            if 'done' in m.get('status',[]): return v
    def log(s): return open(s.logf,errors='replace').read()
    def image(s): return s.ev('(boolean (System/getProperty "img.idx"))')=='true'
    def stop(s,sig=signal.SIGTERM):
        try: os.killpg(s.p.pid,sig)
        except ProcessLookupError: pass
        s.p.wait()
def metas(): return sh('ls -d %s/images/images/*/gen-*/meta'%CACHE).stdout.split()
def until(f,t=600):
    e=time.time()+t
    while time.time()<e:
        if f(): return True
        time.sleep(1)
    return False
def building(): return sh("pgrep -f 'img.Boot (build|run -e).*' | while read p; do tr '\\0' ' ' < /proc/$p/cmdline; done | grep -c '%s'"%CACHE).stdout.strip()!='0'
def idle(t=600): return until(lambda: not building() and not os.path.isdir(CACHE+'/images/building') or not building() and not os.listdir(CACHE+'/images/building'),t)
def result():
    print('%d failed'%len(bad)); sys.exit(bool(bad))

# the project: the small fixture, with an "origin"
os.makedirs(P+'/resources')
sh('GN=60 GROOT=%s GLIBS=%s/fixtures/libs-small.txt python3 %s/fixtures/gen2.py'%(P,H,H))
open(P+'/project.clj','w').write(open(H+'/fixtures/project-830.clj').read().replace(':jvm-opts []',':jvm-opts ["-Xmx3g"]')); open(P+'/.gitignore','w').write('.nrepl-port\ntarget/\n')
open(P+'/src/acme/probe.clj','w').write('(ns acme.probe)\n(defn answer [] :one)\n'); u=open(P+'/dev/user.clj').read(); open(P+'/dev/user.clj','w').write(u.replace('   [clj-reload.core','   [acme.probe]\n   [clj-reload.core',1))
# constants: plain Clojure shares equal strings and the strings in symbols, wherever they are written
open(P+'/src/acme/consts.clj','w').write('''(ns acme.consts)
(defn a [] "lit")
(defn b [] ["lit" 'sym 'n/sym {:k "lit"}])
(defn c [] ['sym "lit"])
''')
u=open(P+'/dev/user.clj').read(); open(P+'/dev/user.clj','w').write(u.replace('   [acme.probe]','   [acme.probe]\n   [acme.consts]',1))
CONSTS='''(let [a (acme.consts/a) [b s q m] (acme.consts/b) [s2 c] (acme.consts/c) i identical? n name]
 {:a-b (i a b) :a-map (i a (:k m)) :a-c (i a c) :b-c (i b c) :sym (i (n s) (n s2)) :qsym (i (n s) (n q)) :intern (mapv (fn [x] (i x (.intern ^String x))) [a b c (:k m) (n s) (n s2) (n q) (namespace q)])
  :here (i a "lit") :here-sym (i (n s) (n 'sym))})'''
def consts(s,at):      # compared with what plain lein says (plain_consts)
    r=s.ev(CONSTS); check('constants are shared as in plain lein, '+at,r==plain_consts(),(r,plain_consts()))
_pc=[]
def plain_consts():
    if not _pc:
        s=Repl(P,cmd=['lein','repl',':headless']); r=s.ev(CONSTS); print('     plain lein:',r); s.stop(); check('plain lein shares them all',r is not None and 'false' not in r,r); _pc.append(r)
    return _pc[0]
G='git -c user.name=x -c user.email=x@x '
sh(G+'init -q -b main && git add -A && '+G+'commit -qm one && git clone -q --bare . %s/origin.git && git remote add origin %s/origin.git && git fetch -q'%(T,T),P)
