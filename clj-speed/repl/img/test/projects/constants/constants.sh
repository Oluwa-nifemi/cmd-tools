#!/bin/bash
# constants.sh PATH/TO/clj-image : probe/core.clj from stock source, and from the image; prints the lines that differ (generated numbers, addresses
# and identical? on strings that stock interns only in AOT code differ by nature). bash 3.2 + BSD tools.
I=${1:?usage: $0 PATH/TO/clj-image}; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I"); H=$(cd "$(dirname "$0")" && pwd)
[ -f /workspace/tools/env.sh ] && . /workspace/tools/env.sh
M=${M2:-$HOME/.m2/repository}/org/clojure
JARS=$M/clojure/1.12.7/clojure-1.12.7.jar:$M/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-constants}; rm -rf "$W"; mkdir -p "$W/src"; cp -R "$H/probe" "$W/src/"; cd "$W" || exit 2
FORM="(require 'probe.core) (probe.core/top-probes) (probe.core/run) (shutdown-agents)"
"${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(do $FORM)" > stock.out 2>&1 || { tail -5 stock.out; exit 1; }
"$I" build --cache cache --cp "src:$JARS" --preload probe.core > build.log 2>&1 || { echo "build failed"; tail -20 build.log; exit 1; }
"$I" start --cache cache --cp "src:$JARS" --preload probe.core -- -e "(do $FORM)" > image.out 2> image.err
fail=0
for x in image; do
  if diff -a stock.out $x.out > $x.diff; then echo "ok $x ($(wc -l < stock.out | tr -d ' ') lines)"; else echo "DIFFERENT $x (< stock, > $x)"; cat $x.diff; fail=1; fi
done
exit $fail
