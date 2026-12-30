#!/bin/bash
# two_builds.sh PATH/TO/clj-image [ROUNDS]: builds that overlap while each cleans up behind itself and may keep one image only, next to a program
# that runs from an image. Every build must succeed, the program must go on, and the images that stay must start. bash 3.2 + BSD tools.
I=$1; N=${2:-6}; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [ROUNDS]" >&2; exit 2; }
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/two.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'kill $run 2>/dev/null; rm -rf "$T"' EXIT; fail=0
export CLJ_IMAGE_KEEP=1 CLJ_IMAGE_JOBS=2
clj() { "$I" "$1" --cache "$T/cache" --cp "src:$JARS" --preload "" "${@:2}"; }
for p in a b; do
  mkdir -p "$T/$p/src/x"; echo "(ns user (:require x.one x.two))" > "$T/$p/src/user.clj"
  echo "(ns x.one) (defn v [] :${p}0)" > "$T/$p/src/x/one.clj"; echo "(ns x.two (:require x.one)) (defn w [] (x.one/v))" > "$T/$p/src/x/two.clj"
done
cd "$T/a" && clj build > "$T/first.log" 2>&1 || { echo "FAIL  first build"; tail -5 "$T/first.log"; exit 1; }
# a program that runs from the first image and loads a class of it late
clj start -- -e "(do (println :up) (while (not (.exists (java.io.File. \"$T/end\"))) (Thread/sleep 100)) (println (x.two/w)))" > "$T/run.out" 2> "$T/run.err" & run=$!
i=0; until grep -q up "$T/run.out" 2>/dev/null || [ $i -ge 300 ]; do sleep 0.1; i=$((i+1)); done
grep -q 'from source' "$T/run.err" && { echo "FAIL  the program did not start from the image"; fail=1; }
many() {      # PROJECT PAUSE OPTION: N builds of changing states
  local n=1
  cd "$T/$1" || exit 1
  sleep "$2"
  while [ $n -le $N ]; do
    echo "(ns x.one) (defn v [] :$1$n)" > src/x/one.clj
    if [ -n "$3" ]; then CLJ_IMAGE_PREDICT=1 clj build > "$T/$1.$n.log" 2>&1; else clj build > "$T/$1.$n.log" 2>&1; fi || echo "$1 build $n: $(tail -2 "$T/$1.$n.log" | tr '\n' ' ')" >> "$T/failed"
    n=$((n+1))
  done
}
for mode in "" predict; do
  rm -f "$T/failed"
  many a 0 "$mode" & A=$!; many b 0.7 "$mode" & B=$!; wait $A $B
  if [ -f "$T/failed" ]; then echo "FAIL  overlapping builds ${mode:-normal}"; cat "$T/failed"; fail=1; else echo "ok    $((2*N)) overlapping builds, ${mode:-normal}"; fi
done
: > "$T/end"; wait $run; [ "$(tail -1 "$T/run.out")" = :a0 ] && echo "ok    the program that ran from an old image" || { echo "FAIL  the program: $(cat "$T/run.out" "$T/run.err")"; fail=1; }
for p in a b; do
  cd "$T/$p" && clj build > "$T/last.log" 2>&1; o=$(clj start -- -e "(println (x.two/w))" 2> "$T/last.err")
  [ "$o" = ":$p$N" ] && [ ! -s "$T/last.err" ] && echo "ok    $p: exact start of the last state" || { echo "FAIL  $p: $o $(cat "$T/last.err")"; fail=1; }
done
n=$(ls -d "$T"/cache/fresh.* "$T"/cache/building/* 2>/dev/null | wc -l | tr -d ' '); [ "$n" = 0 ] && echo "ok    nothing left behind" || { echo "FAIL  left behind: $(ls "$T/cache" "$T/cache/building")"; fail=1; }
exit $fail
