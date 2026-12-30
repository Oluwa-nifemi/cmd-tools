# usage: . run.sh ; start CMD... ; wait port ; eval ; stop
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
. "${TOOLS:-/workspace/tools}/env.sh"
export LEIN_HOME=$W/t/leinhome LEIN_OFFLINE=1 LEINLAUNCH_CACHE=$W/t/cache
# start NAME CMD... : run in background in the current dir, wait for .nrepl-port
start() {
  local name=$1; shift
  rm -f .nrepl-port
  "$@" >$W/t/$name.log 2>&1 </dev/null & SPID=$!
  timeout 600 sh -c 'while [ ! -s .nrepl-port ]; do kill -0 '"$SPID"' 2>/dev/null || exit 1; sleep 0.05; done' || { echo "start $name failed"; tail -20 $W/t/$name.log; return 1; }
  PORT=$(cat .nrepl-port)
}
# kill only the processes we started
stop() { local c=$(ps -o pid= --ppid $SPID); kill $c $SPID 2>/dev/null; wait $SPID 2>/dev/null; for p in $c; do tail --pid=$p -f /dev/null; done; }
