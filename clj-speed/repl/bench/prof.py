
import subprocess,os,time,json,sys,signal,re,statistics
C='/workspace/combo'; D=C+'/new2'
env=dict(os.environ,LEIN_HOME=C+'/leinhome',LEINLAUNCH_CACHE=C+'/q/plans',LEINLAUNCH_IMAGE_HOME=C+'/q/images',LC_CTYPE='C.UTF-8',LEIN_OFFLINE='1')
pf=D+'/.nrepl-port'
def wait(p,t):
    while not (os.path.exists(pf) and open(pf).read().strip()):
        if p.poll() is not None or time.time()-t>120: raise Exception('died '+open('/tmp/prof.log').read()[-800:])
        time.sleep(.005)
    return time.time()-t
def start(cmd,e=env):
    if os.path.exists(pf): os.remove(pf)
    t=time.time(); p=subprocess.Popen(cmd,cwd=D,env=e,stdin=subprocess.DEVNULL,stdout=open('/tmp/prof.log','wb'),stderr=subprocess.STDOUT,start_new_session=True); return p,wait(p,t)
def kill(p):
    os.killpg(p.pid,signal.SIGKILL); p.wait()
def cmd():
    p,_=start(['/workspace/m02/bin/fastlein','repl',':headless'])
    a=open('/proc/%d/cmdline'%p.pid).read().split('\0')[:-1]; kill(p); return a
def variant(a,extra,drop=()): 
    b=[x for x in a if not any(x.startswith(d) for d in drop)]; return b[:1]+list(extra)+b[1:]
if __name__=='__main__':
    a=cmd(); print([x for x in a if len(x)<200])
    for name,ex in [('as shipped',[]),('SerialGC',['-XX:+UseSerialGC']),('ParallelGC',['-XX:+UseParallelGC']),('G1 young 1g',['-Xmn1g','-Xms2g']),('Serial young 1g',['-XX:+UseSerialGC','-Xmn1g','-Xms2g']),('Parallel young 1g',['-XX:+UseParallelGC','-Xmn1g','-Xms2g']),('C1 only',['-XX:TieredStopAtLevel=1']),('AOTClassLinking',['-XX:+AOTClassLinking']),('Serial young 1g + C1',['-XX:+UseSerialGC','-Xmn1g','-Xms2g','-XX:TieredStopAtLevel=1'])]:
        r=[]
        try:
            for i in range(3): p,t=start(variant(a,ex)); r.append(round(t,2)); kill(p)
        except Exception as e: r.append(str(e)[-300:])
        print(name,r,flush=True)
    for i in range(3):
        p,t=start(variant(a,['-Dimg.log=true','-Xlog:gc:file=/tmp/gc%d.log'%i,'-XX:+UsePerfData'])); o=subprocess.run(['jcmd',str(p.pid),'PerfCounter.print'],capture_output=True,text=True).stdout; kill(p)
        print('PHASES %.2f'%t,[l.strip() for l in open('/tmp/prof.log') if l.startswith('[img') and not re.search(r'\] (image|stock|source) ',l)])
        g=[float(x) for x in re.findall(r'Pause.* ([\d.]+)ms',open('/tmp/gc%d.log'%i).read())]; print('GC pauses',len(g),round(sum(g)),'ms')
        print({k:v for k,v in re.findall(r'(sun\.cls\.\S+|java\.ci\.totalTime|java\.cls\.\S+)=(\d+)',o) if re.search('(?i)time|loaded',k)},flush=True)
    L='/workspace/w4-init/async-profiler-4.1-linux-x64/lib/libasyncProfiler.so'
    for i in range(3):
        p,t=start(variant(a,['-agentpath:%s=start,event=ctimer,interval=1ms,threads,file=/tmp/st%d.collapsed,collapsed'%(L,i),'-XX:+UnlockDiagnosticVMOptions','-XX:+DebugNonSafepoints']))
        subprocess.run(['/workspace/w4-init/async-profiler-4.1-linux-x64/bin/asprof','stop','-o','collapsed','-t','-f','/tmp/st%d.txt'%i,str(p.pid)],capture_output=True); kill(p); print('profiled %.2f'%t,os.path.getsize('/tmp/st%d.txt'%i),flush=True)
    kinds=open('/tmp/prof.log').read()
