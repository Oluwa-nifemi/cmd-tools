#!/bin/bash
# delta_gens.sh PATH/TO/clj-image [PATH/TO/OLDER/clj-image] : the generations of a cache with delta images.
# The collector (CLJ_IMAGE_KEEP=1) must keep the whole image that a delta stands on, also while a program runs from the
# delta; a delta whose whole image is gone (another tool's collector) starts from source; with an older clj-image as second
# argument: going back to it in the same cache and forward again. bash 3.2 + BSD tools; clojure 1.12.7 in ~/.m2.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [PATH/TO/OLDER/clj-image]" >&2; exit 2; }; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
O=$2; [ -z "$O" ] || O=$(cd "$(dirname "$O")" && pwd)/$(basename "$O")
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/dgens.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); child=
trap '[ -z "$child" ] || kill $child 2>/dev/null; [ -n "$KEEP" ] || rm -rf "$T"' EXIT
export CLJ_IMAGE_DELTA=1 CLJ_IMAGE_DELTA_MAX=100 CLJ_IMAGE_KEEP=1; fail=0
mkdir -p "$T/src"; cd "$T" || exit 2
echo '(ns user (:require a b))' > src/user.clj
echo '(ns a) (defrecord R [x]) (definterface J (j [])) (defn mk [] (->R 1)) (defn late [] (reify J (j [_] :late)))' > src/a.clj
echo "(ns b (:require a) (:import (a J))) (defn answer [] [(:x (a/mk)) (.j ^J (a/late)) (instance? a.R (a/mk))])" > src/b.clj
C=$T/cache
ok() { echo "ok    $*"; }
bad() { echo "FAIL  $*"; fail=1; }
build() { "$1" build --cache "$C" --cp "src:$JARS" --preload "" > "$T/build.log" 2>&1 || { bad "$2: build"; tail -5 "$T/build.log" | cut -c1-200; }; }
cmp_() {        # TOOL STEP [image|source]
  local img src
  img=$("$1" start --cache "$C" --cp "src:$JARS" --preload "" -- -e '(prn (b/answer) b/v)' 2> "$T/start.err")
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(require 'user)" -e '(prn (b/answer) b/v)')
  if [ -z "$src" ] || [ "$img" != "$src" ]; then bad "$2: image '$img' source '$src' $(grep -m2 clj-image "$T/start.err" | cut -c1-200)"
  elif [ "$3" = image ] && grep -q '^clj-image' "$T/start.err"; then bad "$2: right, but not from the image alone: $(grep -m1 '^clj-image' "$T/start.err" | cut -c1-200)"
  else ok "$2: $img $(grep -m1 '^clj-image' "$T/start.err" | cut -c1-160)"; fi
}
v=0
edit() { v=$((v+1)); grep -v '^(def v ' src/b.clj > b.tmp; echo "(def v $v)" >> b.tmp; mv b.tmp src/b.clj; }
delta_gen() { ls -td "$C"/images/*/gen-*/delta.bin 2>/dev/null | head -1 | sed 's|/delta.bin$||'; }
dangling() {    # deltas whose whole image is not there
  local f b n=0
  for f in "$C"/images/*/gen-*/base; do [ -f "$f" ] || continue; read -r b < "$f"; [ -f "${f%/*/base}/$b/meta" ] || n=$((n+1)); done
  echo $n
}

edit; build "$I" whole; cmp_ "$I" "whole image" image
edit; build "$I" delta; cmp_ "$I" "delta image" image
d=$(delta_gen); [ -n "$d" ] || { bad "no delta image was made"; exit 1; }
base=${d%/*}/$(cat "$d/base")

# a program that runs from the delta and loads classes of the whole image only after the builds below
"$I" start --cache "$C" --cp "src:$JARS" --preload "" -- -e '(prn :up) (flush) (while (not (.exists (java.io.File. "go"))) (Thread/sleep 100)) (prn (b/answer) b/v)' > run.out 2> run.err &
child=$!
n=0; while ! grep -q :up run.out && [ $n -lt 600 ]; do sleep 0.1; n=$((n+1)); done
want="[1 :late true] $v"
for i in 1 2 3; do edit; build "$I" "delta $i while one runs"; done
[ -f "$base/image.jar" ] && [ -f "$base/app.aot" ] && ok "the whole image is kept while deltas stand on it" || bad "the whole image was collected"
[ -f "$d/delta.bin" ] && ok "the delta in use is kept" || bad "the delta in use was collected"
touch go; wait $child; r=$?; child=
[ $r = 0 ] && [ "$(tail -1 run.out)" = "$want" ] && ok "the running program went on: $want" || bad "the running program: exit $r, $(tail -1 run.out) $(tail -3 run.err | cut -c1-160)"
cmp_ "$I" "newest delta" image
edit; build "$I" "after it ended"
[ ! -d "$d" ] && ok "its delta is collected once it has ended" || bad "the old delta stays"
[ "$(dangling)" = 0 ] && ok "no delta without its whole image" || bad "a delta without its whole image"
CLJ_IMAGE_DELTA=0 build "$I" "a whole image"; edit; CLJ_IMAGE_DELTA=0 build "$I" "another whole image"
[ ! -d "$base" ] && ok "the first whole image is collected when no delta needs it" || bad "the first whole image stays: $(ls "$C"/images/*)"

# another collector takes the whole image away
edit; build "$I" "delta"; d=$(delta_gen)
if [ -n "$d" ] && [ -f "$d/base" ]; then
  rm -rf "${d%/*}/$(cat "$d/base")"
  cmp_ "$I" "the delta's whole image removed by hand: from source" source
  edit; build "$I" "after that"; cmp_ "$I" "and the next build" image
else bad "no delta to take the whole image from"; fi

if [ -n "$O" ]; then
  edit; build "$I" "delta"; cmp_ "$I" "delta before going back" image
  cmp_ "$O" "older clj-image, same cache, before it builds" source
  edit; cmp_ "$O" "older clj-image, edited" source
  build "$O" "older clj-image"; cmp_ "$O" "older clj-image, after its build" image
  cmp_ "$I" "forward again (the older one's collector ran)" source
  edit; build "$I" "forward again"; cmp_ "$I" "forward again, after a build" image
  edit; build "$O" "older again"; cmp_ "$O" "older again" image

  # the older one builds and collects while a program runs from a delta: the delta and its whole image must stay, and the
  # program must still be able to load classes it had not used (the reify of a/late)
  edit; build "$I" "a whole or delta image"; edit; build "$I" "a delta"; d=$(delta_gen)
  if [ -n "$d" ] && [ -f "$d/base" ]; then
    base=${d%/*}/$(cat "$d/base"); rm -f go run.out
    "$I" start --cache "$C" --cp "src:$JARS" --preload "" -- -e '(prn :up) (flush) (while (not (.exists (java.io.File. "go"))) (Thread/sleep 100)) (prn (b/answer) b/v)' > run.out 2> run.err &
    child=$!
    n=0; while ! grep -q :up run.out && [ $n -lt 600 ]; do sleep 0.1; n=$((n+1)); done
    want="[1 :late true] $v"
    for i in 1 2 3; do edit; build "$O" "older clj-image, build $i while the delta runs"; done
    [ -f "$base/image.jar" ] && [ -f "$base/app.aot" ] && [ -f "$d/delta.bin" ] && ok "the older collector keeps the delta in use and its whole image" ||
      bad "the older collector removed $([ -f "$d/delta.bin" ] && echo "the whole image under" || echo "") the delta in use"
    touch go; wait $child; r=$?; child=
    [ $r = 0 ] && [ "$(tail -1 run.out)" = "$want" ] && ok "the program loads what it had not used: $want" ||
      bad "the program from the delta: exit $r, $(tail -1 run.out) $(grep -m2 'Exception\|Error' run.err | cut -c1-160)"
    edit; build "$O" "older, after it ended"
    [ ! -d "$base" ] && ok "once it has ended the older collector may take both" || bad "the whole image stays: $base"
  else bad "no delta to run from"; fi
fi
exit $fail
