#!/usr/bin/env python3
"""Images that are built before they are needed: after a quiet time, when a REPL stops, one at a time, cancelled by changes, with a disk
limit. And: nothing but the image itself is a new file. Linux harness, about 15 minutes. usage: test_ahead.py [keep]"""
import os
os.environ['QUIET']='6'
from scenario import *
IM=CACHE+'/images'; probe='/src/acme/probe.clj'
def edit(d,v): open(d+probe,'w').write('(ns acme.probe)\n(defn answer [] %s)\n'%v)
def klog(): return open(IM+'/keeper.log',errors='replace').read()
def ready(): return klog().count(' ready after ')
def exact(d,v,env=None):
    s=Repl(d,env); ok=s.up and s.image() and s.ev('(acme.probe/answer)')==v and 'from source' not in s.log(); return ok,s
def jars(): return {l.split(None,1)[1]:l.split()[0] for l in sh("find %s %s -type f \\( -name '*.jar' -o -perm -u+x \\) -printf '%%i:%%T@ %%p\\n'"%(PRE,IM)).stdout.splitlines()}
os.environ.pop('QUIET'); ENV['FASTLEIN_NO_PREPARE']='1'; W=T+'/wt2'
try:
    r=sh('%s/install.sh --link %s/bin'%(H,HOME)); check('install',r.returncode==0,r.stdout+r.stderr); j0=jars()
    r=sh('%s/install.sh --link %s/bin'%(H,HOME)); check('install again: no program or script is a new file',jars()==j0,(j0,jars()))
    s=Repl(P); check('first start: from source',s.up and not s.image(),s.log()); check('image behind it',until(lambda: ready()==1),klog()); s.stop(); time.sleep(12)
    ok,s=exact(P,':one'); check('restart exact',ok,s.log()); open(P+'/resources/.DS_Store','w').write('x'); time.sleep(20); check('an exact start asks for nothing, nor does a file that the Finder writes',ready()==1 and klog().count('building an image')==1,klog())
    j1=jars()
    edit(P,':two'); check('edit, quiet: image is built while the REPL runs',until(lambda: ready()==2,300),klog()); s.stop(); ok,s=exact(P,':two'); check('stop, start: exact, new code',ok,s.log())
    new=[x for x in jars() if jars()[x]!=j1.get(x)]; check('the second image brings one new jar, nothing else to run',len(new)==1 and new[0].endswith('/image.jar'),new)
    edit(P,':three'); s.stop(signal.SIGKILL); check('killed right after an edit: built all the same',until(lambda: ready()==3,300),klog()); ok,s=exact(P,':three'); check('next start: exact',ok,s.log())
    edit(P,':four'); until(lambda: klog().count('building an image')==4,100); time.sleep(3); edit(P,':five')
    check('a change ends the build',until(lambda: 'given up' in klog(),30),klog()); check('and leaves nothing of it',not [g for g in sh('ls -d %s/images/*/gen-*'%IM).stdout.split() if not os.path.exists(g+'/meta')] and not sh('ls -d %s/fresh.*'%IM).stdout,sh('ls %s %s/images/*'%(IM,IM)).stdout); s.stop(); s=Repl(P); check('start before the image is ready: right code, partly from source',s.up and s.ev('(acme.probe/answer)')==':five' and 'from source' in s.log(),s.log())
    check('then it is built',until(lambda: ready()==4,300),klog()); s.stop(); ok,s=exact(P,':five'); check('and used, exact',ok,s.log())
    # back to an earlier state: known, no build
    n=klog().count('building an image'); edit(P,':two'); time.sleep(15); s.stop(); ok,s=exact(P,':two'); check('an earlier state again: exact without a build',ok and klog().count('building an image')==n,(s.log(),klog()))
    # a start that takes longer than any fixed time to wait (on a Mac: 26 s, most of it from source)
    u=open(P+'/dev/user.clj').read(); n=ready(); edit(P,':slow'); open(P+'/dev/user.clj','w').write(u+'\n(Thread/sleep 25000)\n'); s.stop(signal.SIGKILL); s=Repl(P); check('slow start after an edit: right code',s.up and s.ev('(acme.probe/answer)')==':slow' and 'from source' in s.log(),s.log())
    check('its image is built',until(lambda: ready()>n,300),klog()); s.stop(); time.sleep(12); b=klog().count('building an image'); ok,s=exact(P,':slow'); check('slow and exact',ok,s.log()); time.sleep(15); check('no build after it, no report left behind',klog().count('building an image')==b and not [x for x in os.listdir(IM) if x.startswith('report-')],(klog(),os.listdir(IM)))
    open(P+'/dev/user.clj','w').write(u); edit(P,':two'); s.stop(); time.sleep(8); ok,s=exact(P,':two')
    # two worktrees
    sh('git worktree add -q --detach %s main'%W,P); ok,t=exact(W,':one'); check('new worktree: exact, no lein',ok and 'reusing the plan' in t.log(),t.log())
    n=ready(); edit(P,':six'); edit(W,':seven'); most=0; e=time.time()+400
    while ready()<n+2 and time.time()<e: most=max(most,int(sh("pgrep -fc '[i]mg.Boot build .*%s'"%IM).stdout or 0)); time.sleep(.5)
    check('two worktrees at once: both built, one after the other',ready()==n+2 and most==1,(most,klog())); s.stop(); t.stop()
    ok,s=exact(P,':six'); check('first one exact',ok,s.log()); ok,t=exact(W,':seven'); check('second one exact',ok,t.log())
    # a file that is written all the time
    noise=subprocess.Popen(['bash','-c','while :; do date > resources/noise.txt; sleep 1; done'],cwd=P,start_new_session=True); n=ready(); edit(P,':eight'); ok=until(lambda: ready()>n or klog().count('building an image')>n+1,200); os.killpg(noise.pid,9); check('a file that changes all the time does not prevent it for ever',ok,klog()); s.stop(); until(lambda: ready()>n,300); time.sleep(5)
    # disk limit: only the image in use and the pinned one stay
    r=sh('%s :prepare'%F,P); pin=open(IM+'/pins/'+os.listdir(IM+'/pins')[0]).read().strip(); check(':prepare pins its image',r.returncode==0 and os.path.exists(pin+'/meta'),r.stdout+r.stderr)
    t.stop(); time.sleep(12); ok,t=exact(W,':seven',{'FASTLEIN_DISK_MB':'10'}); before=len(metas()); w=lambda: klog().count('/wt2 ready after '); n=w(); edit(W,':nine'); until(lambda: w()>n,300); time.sleep(5); left=[os.path.dirname(m) for m in metas()]
    check('disk limit: the old ones go, those in use, pinned and new stay',before>3 and len(left)==3 and pin in left,(before,left,klog()[-1500:])); check('the REPL of a kept image goes on',t.ev('(acme.probe/answer)')==':seven'); t.stop(); ok,t=exact(W,':nine'); check('and the new one is used',ok,t.log())
    # damaged image: found and built again
    edit(W,':nine'); g=[g for g in left if g!=pin]; t.stop()
    time.sleep(12); n=ready()
    for m in metas(): open(os.path.dirname(m)+'/image.idx','r+b').truncate(100)
    s=Repl(W); check('damaged images: from source, right code',s.up and s.ev('(acme.probe/answer)')==':nine',s.log()); check('and built again',until(lambda: ready()>n,300),klog()); s.stop(); ok,s=exact(W,':nine'); check('exact again',ok,s.log())
    print(sh(F+' :status',W).stdout); s.stop(); s=Repl(W); n=klog().count('building an image'); edit(W,':last'); check('a build runs',until(lambda: klog().count('building an image')>n,60)); time.sleep(4)
    r=sh(F+' :uninstall',W); check('uninstall during a build: all gone, the REPL goes on',r.returncode==0 and not os.path.lexists(CACHE) and not os.path.lexists(PRE) and s.ev('(acme.probe/answer)')==':nine',(r,sh('find %s | head'%CACHE).stdout)); s.stop(); check('nothing of ours is left running',until(lambda: sh("pgrep -f '%s'"%T).stdout=='',90),sh("pgrep -af '%s'"%T).stdout)
finally:
    sh("pkill -f '%s'"%T)
    if len(sys.argv)<2: shutil.rmtree(T,ignore_errors=True)
    else: print(T)
result()
