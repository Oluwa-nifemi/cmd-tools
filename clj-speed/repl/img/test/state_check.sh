#!/bin/bash
# state_check.sh {small|big}: loads the project from source and from the image (built and trained with dev.sh) and
# compares what state_dump.clj prints, and the warnings. Exit status 0 if equal.   OUT, H as for dev.sh.
set -e
T=$(cd "$(dirname "$0")" && pwd); H=${H:-$(dirname "$T")}
if [ -f /workspace/tools/env.sh ]; then . /workspace/tools/env.sh; fi
case $1 in big) P=/workspace/proj; CPF=/workspace/bench/cp.txt;; small) P=/workspace/small/proj; CPF=/workspace/bench/cp-small.txt;; *) echo "usage: $0 small|big" >&2; exit 2;; esac
if [ -n "$PROJ" ]; then   # dev.sh runs the image on $PROJ; the source load gets the same directories
  export PROJ; mkdir -p "${OUT:-$H/out-$1}"; T2="${OUT:-$H/out-$1}/cp-proj.txt"; sed "s#$P/#$PROJ/#g" $CPF > "$T2"; CPF=$T2; P=$PROJ
fi
if [ -n "$SUB" ]; then   # another class path: dev.sh applies the same sed to it
  export SUB; mkdir -p "${OUT:-$H/out-$1}"; T3="${OUT:-$H/out-$1}/cp-sub.txt"; sed "$SUB" "$CPF" > "$T3"; CPF=$T3
fi
export OUT=${OUT:-$H/out-$1}; D=${D:-$OUT/state}; mkdir -p "$D"
(cd $P && java -Xss4m -Dimg.calls=${CALLS:-false} -Dimg.dump="$D/source.txt" -cp "$(cat $CPF)" clojure.main -e "(load-file \"$T/state_dump.clj\")") > "$D/source.log" 2>&1
"$H/dev.sh" $1 ${RUN:-run} -e "(System/setProperty \"img.calls\" \"${CALLS:-false}\") (System/setProperty \"img.dump\" \"$D/image.txt\") (load-file \"$T/state_dump.clj\")" > "$D/image.log" 2>&1
for m in source image; do grep -E '^(WARNING|REJECTED|Reflection warning|Boxed math)' "$D/$m.log" | sort > "$D/$m.warn" || true; done
wc -l "$D/source.txt" "$D/image.txt"
rc=0
diff "$D/source.txt" "$D/image.txt" > "$D/state.diff" || rc=1
diff "$D/source.warn" "$D/image.warn" > "$D/warn.diff" || rc=1
echo "state diff lines: $(wc -l < "$D/state.diff")  warning diff lines: $(wc -l < "$D/warn.diff")  ($D)"
exit $rc
