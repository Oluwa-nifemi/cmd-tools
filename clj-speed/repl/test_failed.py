#!/usr/bin/env python3
"""A JVM that dies while it starts from an image must not stop the user more than once: killed, damaged image, second damaged image, an error in
the project. Linux harness, about 10 minutes. usage: test_failed.py [keep]"""
import os
os.environ['QUIET']='6'
from scenario import *
os.environ.pop('QUIET'); ENV['FASTLEIN_NO_PREPARE']='1'
IM=CACHE+'/images'; probe='/src/acme/probe.clj'; LINE='the same files now load from source'
def edit(v): open(P+probe,'w').write('(ns acme.probe)\n(defn answer [] %s)\n'%v)
def klog(): return open(IM+'/keeper.log',errors='replace').read()
def ready(): return klog().count(' ready after ')
def aside(): return sh('ls %s/images/*/gen-*/failed'%IM).stdout.split()
def gens(): return [os.path.dirname(m) for m in metas() if not os.path.exists(os.path.dirname(m)+'/failed')]
def answer(s): return s.ev('(acme.probe/answer)') if s.up else None
def exact(v): s=Repl(P); return s.up and s.image() and answer(s)==v and 'units from source' not in s.log(),s
def garble(f):      # same size, other bytes
    n=os.path.getsize(f)
    with open(f,'r+b') as h: h.seek(n//4); h.write(os.urandom(n//2))
def killed():       # while it starts from an image
    p=subprocess.Popen([F,'repl',':headless'],cwd=P,env=ENV,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
    ok=until(lambda: os.path.exists('/proc/%d/cmdline'%p.pid) and b'img.Boot' in open('/proc/%d/cmdline'%p.pid,'rb').read(),30); time.sleep(.4); os.killpg(p.pid,9); p.wait(); return ok
try:
    r=sh('%s/install.sh --link %s/bin'%(H,HOME)); check('install',r.returncode==0,r.stdout+r.stderr)
    # stopped as soon as the port file is there: these starts came up
    def brief(env=None):
        pf=P+'/.nrepl-port'
        if os.path.exists(pf): os.remove(pf)
        log=open(T+'/brief.log','wb'); p=subprocess.Popen([F,'repl',':headless'],cwd=P,env=dict(ENV,**(env or {})),stdin=subprocess.DEVNULL,stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        while not os.path.exists(pf) and p.poll() is None: time.sleep(.002)
        os.killpg(p.pid,15); p.wait(); return open(T+'/brief.log').read()
    logs=[brief({'LEINLAUNCH_NO_BUILD':'1'}) for _ in range(4)]; check('stopped when the port file appears, before there is any image: never a failed start',not any('REPL was up' in l for l in logs),logs)
    s=Repl(P); check('image built',s.up and until(lambda: ready()==1),klog()); s.stop(); ok,s=exact(':one'); check('exact start',ok,s.log()); s.stop(); time.sleep(12)
    # killed while starting, next start at once
    check('a start from the image is killed',killed()); s=Repl(P); check('the next one, at once: from source, one line says so',answer(s)==':one' and not s.image() and s.log().count(LINE)==1,s.log())
    check('the image is set aside',until(lambda: len(aside())==1,30),klog()); check('and another one is built',until(lambda: ready()==2,300),klog()); s.stop(); ok,s=exact(':one'); check('which is used, exact',ok,s.log()); s.stop(); time.sleep(12)
    # the second image of the same content is damaged; its files have the right sizes
    for g in gens(): garble(g+'/image.jar')
    s=Repl(P); check('damaged classes: this start dies',not s.up,s.log()); s=Repl(P); check('the next one: from source, up',answer(s)==':one' and not s.image() and s.log().count(LINE)==1,s.log())
    n=klog().count('building an image'); check('no third image of the same files',until(lambda: 'so no other is built' in klog(),30) and not until(lambda: klog().count('building an image')>n,25),klog()); s.stop(); time.sleep(3)
    s=Repl(P); check('these files go on loading from source, with a line',answer(s)==':one' and not s.image() and 'until the files change' in s.log(),s.log()); print(sh(F+' :status',P).stdout)
    n=ready(); edit(':two'); check('after an edit there are images again',until(lambda: ready()>n,300),klog()); s.stop(); ok,s=exact(':two'); check('exact',ok,s.log()); s.stop(); time.sleep(12)
    n=len(aside()); logs=[brief() for _ in range(12)]; check('12 times stopped when the port file appears: never a failed start',not any('from source' in l or 'not using' in l for l in logs) and len(aside())==n,logs)
    logs=[brief({'LEINLAUNCH_NO_BUILD':'1'}) for _ in range(4)]; check('the same without a process behind it',not any('from source' in l for l in logs),logs); ok,s=exact(':two'); check('then exact',ok,s.log()); s.stop(); time.sleep(12)
    # image killed, source killed, plain Clojure killed: then images again
    def how(): c=sh("tr '\\0' ' ' < /proc/$(pgrep -g %d -n java || echo x)/cmdline"%s.p.pid).stdout; return 'image' if 'img.idx' in c else 'tool' if 'img.noimage' in c else 'plain'
    def kill_early():
        p=subprocess.Popen([F,'repl',':headless'],cwd=P,env=ENV,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
        c=lambda: open('/proc/%d/cmdline'%p.pid,'rb').read(); until(lambda: b'clojure.main' in c() or b'img.Boot' in c(),30); time.sleep(.3); c=c(); os.killpg(p.pid,9); p.wait(); return 'image' if b'img.idx' in c else 'tool' if b'img.noimage' in c else 'plain'
    ways=[kill_early() for _ in range(4)]; check('killed again and again: image, source, plain Clojure, image',ways==['image','tool','plain','image'],ways)
    n=ready(); s=Repl(P); check('after that: up from source with the faster compiler',answer(s)==':two' and how()=='tool',(how(),s.log())); check('and an image comes again',until(lambda: ready()>n,300) and len(gens())==1,klog()); s.stop(); ok,s=exact(':two'); check('exact',ok,s.log()); s.stop(); time.sleep(12)
    # an error in the project is not the image's fault
    n=len(aside()); edit('(this-is-not-defined)'); s=Repl(P); check('error in the project: the start dies',not s.up and 'this-is-not-defined' in s.log(),s.log()); s=Repl(P); check('from source as well',not s.up and LINE in s.log(),s.log()); s=Repl(P); check('and with plain Clojure',not s.up and 'plain Clojure' in s.log(),s.log()); edit(':two')
    ok,s=exact(':two'); check('corrected: the image is used at once, exact',ok and len(aside())==n,(s.log(),aside())); s.stop(); time.sleep(12)
    edit('(this-is-not-defined)'); s=Repl(P); check('error again',not s.up); edit(':two'); ok,s=exact(':two'); check('corrected before the next start: exact',ok,s.log()); s.stop(); time.sleep(12)
    # damaged class cache of the JDK
    for g in gens(): garble(g+'/app.aot')
    s=Repl(P); first=s.up; print('     garbled class cache: the start %s'%('comes up' if first else 'dies'))
    if not first: s=Repl(P)
    check('damaged class cache: one start lost at most',answer(s)==':two',s.log()); s.stop()
    # the training run of a build fails: once, twice
    def nocache(): return [g for g in gens() if not os.path.exists(g+'/app.aot')]
    time.sleep(12); n=ready(); edit(':three'); s=Repl(P,{'CLJ_IMAGE_TEST_TRAINFAIL':'1'}); check('training fails once: the image has its class cache',until(lambda: ready()>n,300) and not nocache(),klog()); s.stop(); time.sleep(12)
    n=ready(); edit(':four'); s=Repl(P,{'CLJ_IMAGE_TEST_TRAINFAIL':'2'}); check('it fails twice: published without one',until(lambda: ready()>n,400) and len(nocache())==1,klog()); s.stop(); time.sleep(12)
    n=klog().count('building an image'); ok,s=exact(':four'); check('its start is exact',ok,s.log()); check('no build after it',not until(lambda: klog().count('building an image')>n,25),klog()); check(':status says so','without class cache' in sh(F+' :status',P).stdout); s.stop(); time.sleep(12)
    r=sh(F+' :on'); check(':on forgets what failed',r.returncode==0 and not aside() and not os.path.exists(IM+'/starts'),r.stderr)
finally:
    sh("pkill -f '%s'"%T)
    if len(sys.argv)<2: shutil.rmtree(T,ignore_errors=True)
    else: print(T)
result()
