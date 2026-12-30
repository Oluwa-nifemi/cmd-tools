#!/usr/bin/env python3
"""The installed package from outside, as startrepl would use it: install, start, edits, new worktree, prepared main branch,
fallbacks, switch, uninstall. Linux harness: needs lein, JDK 27, rustc, a filled ~/.m2. usage: test_install.py [KEEPDIR]"""
from scenario import *
lein=shutil.which('lein')
try:
    r=sh('%s/install.sh --link %s/bin'%(H,HOME)); check('install',r.returncode==0 and os.path.islink(F),r.stdout+r.stderr); print(r.stdout)
    before=os.stat(PRE+'/leinlaunch'); r=sh('%s/install.sh --link %s/bin'%(H,HOME)); a=os.stat(PRE+'/leinlaunch'); check('install again: the same binary stays',r.returncode==0 and (a.st_ino,a.st_mtime_ns)==(before.st_ino,before.st_mtime_ns),r.stderr)
    check('lein is what it was',shutil.which('lein')==lein); r=sh(F+' version',P); check('another task is plain lein','Leiningen' in r.stdout and 'leinlaunch' not in r.stderr,r.stdout+r.stderr)
    s=Repl(P); check('first start: from source',s.up and not s.image() and s.ev('(acme.probe/answer)')==':one',s.log())
    check('an image is built behind it',until(metas),sh('tail -20 %s/images/*/build.log'%CACHE).stdout); s.stop(); idle()
    s=Repl(P); check('restart: from the image, all of it',s.up and s.image() and 'from source' not in s.log(),s.log()); consts(s,'from the image')
    s.ev("(require 'acme.consts :reload)"); consts(s,'after :reload'); s.stop(); idle()
    check('main is known to be prepared or gets it',until(lambda: 'main branch prepared' in sh(F+' :status',P).stdout,900),sh('cat %s/main/*.log'%CACHE).stdout); idle()
    # an edit: prefix, then exact
    f=P+'/src/acme/probe.clj'; open(f,'w').write('(ns acme.probe)\n(defn answer [] :two)\n'); n=len(metas())
    s=Repl(P); check('after an edit: new code, up to the edit from the image',s.up and s.image() and s.ev('(acme.probe/answer)')==':two' and 'from source' in s.log(),s.log()); consts(s,'after an edit')
    check('and an image of that state is built',until(lambda: len(metas())>n),sh('tail -20 %s/images/*/build.log'%CACHE).stdout); s.stop(); idle()
    s=Repl(P); check('the next start is exact',s.up and s.image() and s.ev('(acme.probe/answer)')==':two' and 'from source' not in s.log(),s.log()); s.stop()
    sh('git checkout -q .',P); s=Repl(P); check('edit undone: the first image again, exact',s.up and s.ev('(acme.probe/answer)')==':one' and 'from source' not in s.log(),s.log()); s.stop(); idle()
    # main moves on; prepare; a worktree of the new commit starts exact
    W2=T+'/other'; sh('git clone -q %s/origin.git %s'%(T,W2)); open(W2+'/src/acme/probe.clj','w').write('(ns acme.probe)\n(defn answer [] :three)\n'); sh(G+'commit -qam two && git push -q origin main',W2)
    r=sh('git fetch -q && %s :prepare'%F,P); check(':prepare after a fetch',r.returncode==0 and 'is ready' in r.stdout,r.stdout+r.stderr); st=sh('git status --short; git worktree list',P).stdout; check('it leaves nothing in the repository',st.count('\n')==1,st)
    r=sh('%s :prepare'%F,P); check(':prepare again: nothing to do',r.returncode==0 and 'there is an image' in r.stdout,r.stdout)
    N=T+'/wt-new'; sh('git worktree add -q --detach %s origin/main'%N,P); s=Repl(N); check('first start in a new worktree of it: exact, without lein',s.up and s.image() and s.ev('(acme.probe/answer)')==':three' and 'from source' not in s.log() and 'reusing the plan' in s.log(),s.log()); s.stop()
    # fallbacks
    s=Repl(P,{'FASTLEIN_OFF':'1'}); check('FASTLEIN_OFF=1: plain lein',s.up and not s.image() and 'switched off' in s.log(),s.log()); s.stop()
    sh(F+' :off'); s=Repl(P); check(':off: plain lein',s.up and not s.image() and 'switched off' in s.log(),s.log()); s.stop(); r=sh(F+' :on'); s=Repl(P); check(':on again: image',s.up and s.image(),s.log()); s.stop()
    b=PRE+'/leinlaunch'; os.rename(b,b+'.x'); s=Repl(P); check('leinlaunch missing: plain lein',s.up and not s.image(),s.log()); s.stop()
    # a binary, as a damaged program is (bash 3.2 would run a text file as a script)
    open(b,'wb').write(b'\xcf\xfa\xed\xfe\x0c\0\0\x01 not a program'); os.chmod(b,0o755); s=Repl(P); check('leinlaunch damaged: plain lein',s.up and not s.image(),s.log()); s.stop(); os.remove(b); os.rename(b+'.x',b)
    s=Repl(P,{'FASTLEIN_CACHE':'/proc/nowhere'}); check('cache not writable: plain lein',s.up and not s.image(),s.log()); s.stop()
    for m in metas():
        for x in ('app.aot','image.idx'): open(os.path.dirname(m)+'/'+x,'r+b').truncate(1000)
    s=Repl(P); check('images damaged: from source, right code',s.up and s.ev('(acme.probe/answer)')==':one',s.log()); s.stop(); idle()
    r=sh(F+' :status',P); print(r.stdout); check(':status',r.returncode==0 and 'programs:' in r.stdout)
    r=sh('cd %s && %s :uninstall'%(P,F)); left=[x for x in (F,PRE,CACHE) if os.path.lexists(x)]; check('uninstall removes all',r.returncode==0 and not left,(r.stdout,r.stderr,left)); s=Repl(P,cmd=['lein','repl',':headless']); check('lein works as before',s.up and s.ev('(acme.probe/answer)')==':one',s.log()); s.stop()
finally:
    sh("pkill -f '%s'"%T)
    if len(sys.argv)<2: shutil.rmtree(T,ignore_errors=True)
result()
