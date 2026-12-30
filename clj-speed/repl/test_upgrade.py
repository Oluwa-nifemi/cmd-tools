#!/usr/bin/env python3
"""Installing over an older package (try-install-2, from this repository's history): main is prepared again by itself, a new worktree of it
starts exact, images nobody can use go away, a REPL that runs from one goes on. And what :prepare leaves behind. usage: test_upgrade.py [keep]"""
import os
os.environ['QUIET']='6'
from scenario import *
os.environ.pop('QUIET'); IM=CACHE+'/images'; MAIN=CACHE+'/main'; OLD='380cb70972948c9cb966fd52a48a02825a1fdc10'
def locks(): return sh('ls -d %s/*.lock'%MAIN).stdout.split()
def quiet(): return until(lambda: sh("pgrep -f 'control :(prepare|upgrade)|img.Boot build'").stdout=='',600)
try:
    r=sh('mkdir old && git -C %s archive %s | tar xf - -C old && old/install.sh --link %s/bin'%(H,OLD,HOME)); check('the older package',r.returncode==0 and 'try-install-2' in r.stdout,r.stdout+r.stderr)
    ENV['FASTLEIN_NO_PREPARE']='1'; s=Repl(P); check('its image',s.up and until(lambda: len(metas())==1),s.log()); s.stop(); time.sleep(12)
    r=sh(F+' :prepare',P); check('main prepared by it','is ready' in r.stdout or 'there is an image' in r.stdout,r.stdout+r.stderr); old=metas()
    s=Repl(P); check('a REPL runs from an old image',s.up and s.image(),s.log()); used=[g for g in map(os.path.dirname,old) if os.path.exists('%s/users/%d'%(g,s.p.pid))]
    r=sh('%s/install.sh --link %s/bin'%(H,HOME)); check('installed over it',r.returncode==0 and 'in the background' in r.stdout,r.stdout+r.stderr)
    check(':status does not call main prepared yet','NOT prepared' in sh(F+' :status',P).stdout or not quiet()); check('main is prepared again by itself',quiet() and 'is ready' in open(IM+'/upgrade.log').read(),open(IM+'/upgrade.log').read())
    st=sh(F+' :status',P).stdout; check(':status says prepared','main branch prepared' in st,st)
    N=T+'/wt-new'; sh('git worktree add -q --detach %s origin/main'%N,P); n=Repl(N); check('new worktree of main: exact',n.up and n.image() and n.ev('(acme.probe/answer)')==':one' and 'from source' not in n.log(),n.log()); n.stop()
    left=[g for g in map(os.path.dirname,old) if os.path.exists(g+'/meta')]; check('old images are gone except the one in use',len(used)==1 and left==used,(old,used,left)); check('its REPL goes on',s.ev('(do (require (quote acme.probe) :reload) (acme.probe/answer))')==':one'); s.stop(); time.sleep(2)
    sh('bash %s/img/bin/clj-image clean %s'%(PRE,IM)); check('and that one later',not os.path.exists(used[0])); check('one set of compiled classes stays',len(os.listdir(IM+'/tool'))==1,os.listdir(IM+'/tool'))
    # :prepare: its marker, its lock
    r=sh(F+' :prepare',P); check(':prepare: nothing to do, nothing said on stderr','there is an image' in r.stdout and not r.stderr,r.stdout+r.stderr)
    sh('rm %s/*.tool'%MAIN); r=sh(F+' :prepare',P); check('marker of another version: checked again',r.returncode==0 and 'is ready' in r.stdout and not r.stderr and not locks(),(r.stdout,r.stderr,locks()))
    W=T+'/other'; sh('git clone -q %s/origin.git %s'%(T,W)); open(W+'/src/acme/probe.clj','w').write('(ns acme.probe)\n(nothing-of-this-name)\n'); sh(G+'commit -qam bad && git push -q origin main && git -C %s fetch -q'%P,W)
    r=sh(F+' :prepare',P); check('a commit that does not load: failed, no lock',r.returncode!=0 and 'the build failed' in r.stdout and not r.stderr and not locks(),(r.stdout,r.stderr,locks()))
    open(W+'/src/acme/probe.clj','w').write('(ns acme.probe)\n(defn answer [] :good)\n'); sh(G+'commit -qam good && git push -q origin main && git -C %s fetch -q'%P,W)
    p=subprocess.Popen([F,':prepare'],cwd=P,env=ENV,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True,preexec_fn=lambda: signal.signal(signal.SIGINT,signal.SIG_DFL)); b=lambda: sh("pgrep -f 'img.Boot build %s'"%IM).stdout
    check('interrupted while it builds',until(lambda: b()!='',60)); os.killpg(p.pid,signal.SIGINT); p.wait(); check('no lock, no build left',until(lambda: b()=='',20) and not locks(),(b(),locks(),p.stdout.read()))
    r=sh(F+' :prepare',P); check('again: done',r.returncode==0 and 'is ready' in r.stdout and not locks(),r.stdout+r.stderr)
finally:
    sh("pkill -f '%s'"%T)
    if len(sys.argv)<2: shutil.rmtree(T,ignore_errors=True)
    else: print(T)
result()
