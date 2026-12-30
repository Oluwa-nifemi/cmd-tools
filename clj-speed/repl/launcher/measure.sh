#!/bin/sh
# runs inside one bench slot
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
. /workspace/tools/env.sh
export LEIN_HOME=$W/benchhome LEIN_OFFLINE=1 LEINLAUNCH_CACHE=$W/benchcache
B=/workspace/bench/bench.py; D=$W/sp
rm -rf $W/benchcache
cd $D
echo "== populate (miss)"; python3 $B -n 1 -d $D -- $W/leinlaunch repl :headless; grep leinlaunch /tmp/bench-last.log
P=$($W/leinlaunch plan repl :headless) && echo "plan $P"
grep '^cp' $P | cut -f2 | paste -sd: > $W/cp.plan
echo "== lein"; python3 $B -n 3 -d $D -- lein repl :headless
echo "== leinlaunch hit"; python3 $B -n 3 -d $D -- $W/leinlaunch repl :headless
echo "== up to exec only, 10 runs each"
python3 - <<'PY'
import os,subprocess,time,statistics
W=os.environ['W']
def t(cmd,env):
    xs=[]
    for i in range(10):
        a=time.perf_counter(); subprocess.run(cmd,env=env,check=True,stdout=subprocess.DEVNULL); xs.append(time.perf_counter()-a)
    return statistics.median(xs),min(xs),max(xs)
e=dict(os.environ)
print('lein version   median/min/max s: %.3f %.3f %.3f'%t(['lein','version'],e))
print('lein classpath median/min/max s: %.3f %.3f %.3f'%t(['lein','classpath'],e))
e['LEINLAUNCH_EXEC']='/bin/true'
print('hit to exec    median/min/max s: %.4f %.4f %.4f'%t([W+'/leinlaunch','repl',':headless'],e))
PY
