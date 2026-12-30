#!/bin/bash
# soft_edits.sh SEED...: for each seed, edits N (env, default 12) files of the small project (bench/edits.py) and compares
# the image built from the original project, started on the edited one, with a source load of the edited one: namespace
# state and the results of calling the application's fns. Needs a built and trained image (OUT, H as for dev.sh).
T=$(cd "$(dirname "$0")" && pwd); H=${H:-$(dirname "$T")}
OUT=${OUT:-$H/out-small}; export OUT; W=${W:-$OUT/soft}; mkdir -p "$W"
rc=0
for seed in "$@"; do
  python3 /workspace/bench/edits.py /workspace/small/proj "$W/p$seed" ${N:-12} $seed > "$W/p$seed.edits"
  if PROJ="$W/p$seed" D="$W/state$seed" CALLS=true "$T/state_check.sh" small > "$W/check$seed.log" 2>&1; then r=ok; else r=DIFF; rc=1; fi
  echo "seed $seed: $r ($(cut -d' ' -f1 "$W/p$seed.edits" | sort | uniq -c | tr '\n' ' ')) $(grep 'clj-image:' "$W/state$seed/image.log" | head -1)"
  tail -1 "$W/check$seed.log"
done
exit $rc
