#!/bin/bash
# jar_delta.sh: the image of the small project, started with another class path (one jar in another version, one more, one
# fewer, shadowing, reordered), against a source load with that class path. Exit status 0 if all agree.
# Needs a built image (OUT, H as for dev.sh); JARS_DIR holds ordered-1.15.12.jar and medley-1.8.1.jar (Clojars).
T=$(cd "$(dirname "$0")" && pwd); H=${H:-$(dirname "$T")}; OUT=${OUT:-$H/out-small}; export OUT; W=${W:-$OUT/jardelta}
J=${JARS_DIR:-/tmp/a/jars}; mkdir -p "$W"
for j in org/flatland/ordered/1.15.12/ordered-1.15.12.jar dev/weavejester/medley/1.8.1/medley-1.8.1.jar; do
  [ -f "$J/$(basename $j)" ] || { mkdir -p "$J"; curl -sfL -o "$J/$(basename $j)" "https://repo.clojars.org/$j"; } || exit 2
done
M=/root/.m2/repository
rc=0
one() {   # name sed-expression
  if SUB="$2" RUN=noaot CALLS=true D="$W/$1" "$T/state_check.sh" small > "$W/$1.log" 2>&1; then r=ok; else r=DIFF; rc=1; fi
  echo "$1: $r  $(grep -h '^clj-image:' "$W/$1/image.log" 2>/dev/null | head -1)"; tail -1 "$W/$1.log"
}
one version "s#honeysql/2.8.85/honeysql-2.8.85.jar#honeysql/2.7.1364/honeysql-2.7.1364.jar#"
one more-at-end "s#\$#:$J/ordered-1.15.12.jar#"
one shadowing "s#:$M/#:$J/medley-1.8.1.jar:$M/#"
one fewer "s#:[^:]*/markdown-to-hiccup-0.6.2.jar##"
one moved "s#:\\([^:]*/honeysql-2.8.85.jar\\)\\(.*\\)#\\2:\\1#"
one rotated "s#\(\(:[^:]*\.jar\)\{60\}\)\(.*\)#\3\1#"
exit $rc
