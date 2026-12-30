#!/bin/bash
# state_compare.sh PROJECT PLAN IMAGECACHE OUT: starts the plan's REPL twice from source and once from the image of
# IMAGECACHE, runs state_full.clj in each over nREPL, and compares. Records that differ between the two source runs
# are listed apart (noise). Exit status 0 if the image run differs in nothing else.
set -e
T=$(cd "$(dirname "$0")" && pwd); P=$1; PLAN=$2; CACHE=$3; mkdir -p "$4"; OUT=$(cd "$4" && pwd)
mkdir -p "$OUT/agent" "$OUT/nocache"
printf 'Agent-Class: OpenAgent\nCan-Redefine-Classes: true\n' > "$OUT/agent/mf"
javac -d "$OUT/agent" "$T/OpenAgent.java"
(cd "$OUT/agent" && jar cfm agent.jar mf OpenAgent.class)
run() { # NAME CACHE
  (cd "$P" && python3 "$T/repl_eval.py" --log "$OUT/$1.log" \
    -e "(System/setProperty \"img.dump.agent\" \"$OUT/agent/agent.jar\")" \
    ${FULL:+-e "(System/setProperty \"img.dump.full\" \"$FULL\")"} \
    -e "(do (load-file \"$T/state_full.clj\") ((resolve 'img.state-dump/dump) \"$OUT/$1.txt\"))" \
    -- "$T/../bin/clj-image" start --cache "$2" --plan "$PLAN")
}
for r in ${RUNS:-source1 source2 image}; do
  case $r in image*) run $r "$CACHE";; *) run $r "$OUT/nocache";; esac
done
python3 "$T/state_compare.py" "$OUT"
