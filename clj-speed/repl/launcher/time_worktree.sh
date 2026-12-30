#!/bin/sh
# start-to-exec of java on the first start in a new worktree of the feature fixture. Run test_features.sh first.
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
T=$W/ft
. $W/run.sh
export HOME=$T/home LEIN_HOME=$T/lein LEINLAUNCH_CACHE=$T/cache-time LEIN_JVM_OPTS="-XX:+TieredCompilation -XX:TieredStopAtLevel=1 -Duser.home=$T/home"
unset LEIN_OFFLINE
rm -rf $T/cache-time $T/tw*; cd $T/p; rm -rf target; git worktree prune
start seed $W/leinlaunch repl :headless && stop
for i in 1 2 3 4 5 6 7 8 9 10; do git worktree add -q --detach $T/tw$i; done
for i in 1 2 3 4 5 6 7 8 9 10; do cd $T/tw$i; W=$W python3 -c "
import subprocess,time,os
e=dict(os.environ,LEINLAUNCH_EXEC='/bin/true'); e.pop('LC_CTYPE',None)   # python adds it; it is part of the key
a=time.perf_counter(); r=subprocess.run([os.environ['W']+'/leinlaunch','repl',':headless'],env=e,capture_output=True,text=True)
print('%.1f ms reused=%s' % ((time.perf_counter()-a)*1000, 'reusing' in r.stderr))"; done
cd $T/p; rm -rf $T/tw* $T/cache-time; git worktree prune
