#!/bin/bash
# kill_build.sh PATH/TO/clj-image [N] : builds killed (KILL, whole process group, every other time TERM) at N moments spread over a
# build. After each: a start gives what the source gives; after every fifth also: the next build completes, its image is exact and right.
# bash 3.2 + BSD tools.
I=$1; N=${2:-20}; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [N]" >&2; exit 2; }; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/kill.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT; fail=0; cd "$T"; mkdir src
echo '(ns r) (def reg (atom [])) (defmacro known [] (vec @reg))' > src/r.clj
req=; i=0; while [ $i -lt 40 ]; do echo "(ns n$i (:require r)) (swap! r/reg conj $i) (def v (count (r/known))) (defrecord R$i [x])" > src/n$i.clj; req="$req n$i"; i=$((i+1)); done
echo "(ns user (:require$req)) (def all [$(i=0; while [ $i -lt 40 ]; do printf 'n%s/v ' $i; i=$((i+1)); done)])" > src/user.clj
b() { "$I" build --cache "$T/c" --cp "src:$JARS" --preload ""; }
F='(prn (hash user/all) (count @r/reg) (count (r/known)))'
compare() {  # WHEN exact|any
  local a s; a=$("$I" start --cache "$T/c" --cp "src:$JARS" --preload "" -- -e "$F" 2> err); s=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(require 'user)" -e "$F")
  if [ "$a" != "$s" ]; then echo "WRONG $1: image $a source $s"; cat err; fail=1; elif [ $2 = exact ] && [ -s err ]; then echo "FAIL  $1: not exact"; cat err; fail=1; else echo "ok    $1  $s  $(head -1 err)"; fi
}
t0=$(date +%s); b > log 2>&1 || { cat log; exit 1; }; echo "(def extra 0)" >> src/n0.clj; b > log 2>&1; t1=$(date +%s); ms=$(( (t1 - t0) * 500 ))
compare "first" exact
set -m; k=1
while [ $k -le $N ]; do
  n=$(( k * 7 % 40 )); echo "(swap! r/reg conj :e$k)" >> src/n$n.clj
  b > log 2>&1 & p=$!
  sleep $(awk "BEGIN{print $ms * $k / ($N + 1) / 1000}")
  if [ $((k % 2)) = 0 ]; then kill -TERM -$p 2>/dev/null; else kill -KILL -$p 2>/dev/null; fi; wait $p 2>/dev/null
  compare "killed at $k/$((N + 1)) of $ms ms" any
  if [ $((k % 5)) = 0 ]; then b > log 2>&1 || { echo "FAIL  build after kills"; tail -5 log; fail=1; }; compare "built after $k" exact; fi
  k=$((k+1))
done
echo "left in the store: $(ls "$T/c/store/tmp" | wc -l | tr -d ' ') temporary, $(ls "$T/c/store/units" | wc -l | tr -d ' ') units; images $(ls -d "$T"/c/images/*/gen-* | wc -l | tr -d ' ')"
exit $fail
