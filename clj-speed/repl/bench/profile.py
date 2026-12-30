#!/usr/bin/env python3
"""Where the time of an image start goes. usage: profile.py FULLDIR ASPROF_DIR [RUNS]
FULLDIR is a finished bench/full.sh WORKDIR; ASPROF_DIR an unpacked async-profiler 4.x. Prints phases (3 runs), HotSpot's
class counters, and the main thread's samples by what was running. Profiling itself makes a start slower."""
import subprocess,os,time,sys,signal,re,collections,statistics as st
W,AP=[os.path.abspath(x) for x in sys.argv[1:3]]; N=int(sys.argv[3]) if len(sys.argv)>3 else 3; D=W+'/main'
env=dict(os.environ,LEIN_HOME=W+'/lein-home',FASTLEIN_CACHE=W+'/cache',FASTLEIN_NO_PREPARE='1',LC_CTYPE=os.environ.get('LC_CTYPE','en_US.UTF-8'),LEIN_SILENT='1',LEINLAUNCH_NO_BUILD='1'); pf=D+'/.nrepl-port'; LOG='/tmp/profile.log'
def start(cmd):
    if os.path.exists(pf): os.remove(pf)
    t=time.time(); p=subprocess.Popen(cmd,cwd=D,env=env,stdin=subprocess.DEVNULL,stdout=open(LOG,'wb'),stderr=subprocess.STDOUT,start_new_session=True)
    while not (os.path.exists(pf) and open(pf).read().strip()):
        if p.poll() is not None or time.time()-t>200: sys.exit('no start: '+open(LOG).read()[-900:])
        time.sleep(.003)
    return p,time.time()-t
def kill(p): os.killpg(p.pid,signal.SIGKILL); p.wait()
p,_=start([W+'/bin/fastlein','repl',':headless'])
a=subprocess.run(['ps','-ww','-o','args=','-p',str(p.pid)],capture_output=True,text=True).stdout.split(); kill(p)
if 'img.Boot' not in a: sys.exit('not an image start: '+open(LOG).read()[:300])
w=lambda *x: a[:1]+list(x)+a[1:]
print('plain image start:',' '.join('%.2f'%(lambda r:(kill(r[0]),r[1])[1])(start(w())) for _ in range(N)),'s to .nrepl-port')
P=['main','checked','clojure','user','preloaded']; rows=[]
for i in range(N):
    g='/tmp/profile-gc%d.log'%i; p,t=start(w('-Dimg.log=true','-Xlog:gc:file='+g)); kill(p); m={}
    for l in open(LOG,errors='replace'):
        x=re.match(r'\[img (\d+) ms\] (\w+)',l)
        if x and x.group(2) in P: m[x.group(2)]=int(x.group(1))
    gc=sum(float(x) for x in re.findall(r'Pause.* ([\d.]+)ms',open(g).read())); rows.append([m['main'],m['clojure']-m['main'],m['user']-m['clojure'],round(t*1000)-m['preloaded'],round(gc),round(t*1000)])
print('phases in ms (every load unit is logged, which costs time):')
for k,c in zip(['JVM start until main','Clojure runtime (staleness check runs beside it)','user.clj and everything it requires','lein\'s init form: nREPL server, incomplete.core','(GC pauses, inside the above)','total'],zip(*rows)): print('  %-52s %s  median %d'%(k,' '.join('%6d'%x for x in c),st.median(c)))
p,_=start(w('-XX:+UsePerfData')); o=subprocess.run(['jcmd',str(p.pid),'PerfCounter.print'],capture_output=True,text=True,env=env).stdout; kill(p); c=dict(re.findall(r'(\S+)=(\d+)',o))
print('classes: %s from the AOT cache, %s loaded otherwise; loading %.2f s, linking and verifying %.2f s, running initialisers %.2f s (1 run)'%(c['java.cls.sharedLoadedClasses'],c['java.cls.loadedClasses'],int(c['sun.cls.appClassLoadTime.self'])/1e9,int(c['sun.cls.classLinkedTime'])/1e9,int(c['sun.cls.classInitTime.self'])/1e9))
G=[('clj-reload: scan of all project files at load',r'^clj_reload/'),('cider-nrepl: Java source parser warm-up',r'^orchard/java'),('incomplete.core: class list for completion',r'^incomplete/'),('refer (names of other namespaces)',r'^clojure/core\$refer|FastRefer|^clojure/core\$ns_publics'),('eval or compile at load time',r'^clojure/lang/Compiler\.(eval|load|compile)'),('regular expressions',r'^java/util/regex/'),
 ('gen-class, proxy, reflection',r'^java/lang/(reflect|Class\.(getMethods|getDeclared))|^clojure/core\$(proxy|gen)'),('class loading and linking (JVM)',r'InstanceKlass::|SystemDictionary|ClassLoader|LinkResolver|Dictionary::'),('protocols and multimethods',r'extend|MultiFn|emit_method|protocol'),('spec, schema and malli registration',r'^(clojure/spec|schema/|malli/)'),
 ('var, metadata and constant creation',r'^clojure/lang/(Lz|LazyMeta|LzUnit|Var|Namespace|Symbol|Keyword|RT\.(map|vector|keyword|var))')]
R=collections.defaultdict(list); U=collections.defaultdict(list); T=[]
for i in range(N):
    f='/tmp/profile-%d.txt'%i; p,_=start(w('-agentpath:%s/lib/libasyncProfiler.so=start,event=ctimer,interval=1ms,threads'%AP,'-XX:+UnlockDiagnosticVMOptions','-XX:+DebugNonSafepoints')); subprocess.run([AP+'/bin/asprof','stop','-o','collapsed','-t','-f',f,str(p.pid)],capture_output=True); kill(p)
    cat=collections.Counter(); un=collections.Counter(); th=collections.Counter()
    for l in open(f,errors='replace'):
        s,n=l.rsplit(' ',1); fr=s.split(';'); n=int(n); k=re.sub(r'\d+|tid=\S*|[\[\]#]','',fr[0]).strip() or 'JVM internal'; th[k]+=n
        if not any('img/Boot.main' in x for x in fr[:14]): continue
        last=max([i for i,x in enumerate(fr) if '__init' in x] or [0])       # user.clj itself is loaded by the compiler: only what the innermost file does counts
        cat[next((g for g,r in G if any(re.search(r,x) for x in (fr[last:] if 'compile' in g else fr))),'other top-level code of libraries and app')]+=n
        u=[x for x in fr if '__init' in x]; un[u[-1].split('__init')[0] if u else '-']+=n
    t=sum(cat.values()); T.append((t,th.most_common(6)))
    for g in [g for g,_ in G]+['other top-level code of libraries and app']: R[g].append(100*cat[g]/t)
    app=sum(v for k,v in un.items() if k.startswith('acme')); U['the 1000 application namespaces'].append(100*app/t)
    for k,v in un.items(): U[k].append(100*v/t)
print('main thread, share of CPU samples in % (a sample counts for the first line that matches its stack):')
for g,v in sorted(R.items(),key=lambda x:-st.median(x[1])): print('  %-52s %s  median %.1f'%(g,' '.join('%5.1f'%x for x in v),st.median(v)))
print('by namespace being initialised (own share, without those it requires):')
for g,v in sorted(U.items(),key=lambda x:-sum(x[1]))[:16]: print('  %-52s %s'%(g,' '.join('%5.1f'%x for x in v)))
print('samples by thread, last run:',T[-1][1])
