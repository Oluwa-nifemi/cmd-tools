#!/bin/bash
# delta_check.sh --project DIR --cp-file FILE [options]      (bash 3.2 + BSD tools; java from JAVA_HOME or PATH)
# Builds a whole image of a copy of the project, then for each kind of edit (function, macro, record, protocol; a new
# definition appended to one source file): builds again (a delta image), starts from it, and compares the loaded state
# with a from-source start. One line per edit. The project itself is not touched; images go to a cache of their own.
#   --preload ns,ns   namespaces to have loaded, as for clj-image (default nrepl.server,cider.nrepl); name your app's
#                     main namespaces here, or only what user.clj requires is in the image and compared
#   --file REL        source file to edit, relative to the project directory
#   --at PERCENT      or: the file at this position of the load order, among the project's files (default 90);
#                     several as in 100,40,0
#   --work DIR        where the copy, the cache and the logs go (default: a new directory under TMPDIR)
#   --no-state        only the builds and their times, no comparison with a from-source start
#   --calls PREFIX    also call every public function of the namespaces under PREFIX in both starts and compare the
#                     results. Only for code without side effects.
#   --kill            before each delta build, start one and kill -9 it (script and JVM) once while it compiles and once
#                     while it writes; then check that the whole image is unchanged, that a start is still right, and
#                     that the next build is right and removes the leftovers
#   KIND...           of: function macro record protocol (default: all four)
T=$(cd "$(dirname "$0")" && pwd); H=$(dirname "$T"); CI=$H/bin/clj-image
project= cpfile= preload= file= at=90 work= state=1 calls= kinds= dokill=
usage() { sed -n '2,/^T=/p' "$0" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case $1 in
    --project) project=$2; shift;; --cp-file) cpfile=$2; shift;; --preload) preload=$2; shift;;
    --file) file=$2; shift;; --at) at=$2; shift;; --work) work=$2; shift;; --no-state) state=;; --kill) dokill=1;; --calls) calls=$2; shift;;
    function|macro|record|protocol) kinds="$kinds $1";; *) usage;;
  esac
  shift
done
[ -n "$project" ] && [ -n "$cpfile" ] || usage
kinds=${kinds:-function macro record protocol}
J=${JAVA_HOME:+$JAVA_HOME/bin/}java
if [ -f "$cpfile" ]; then cpfile=$(cd "$(dirname "$cpfile")" && pwd)/$(basename "$cpfile"); fi
phys=$(cd "$project" && pwd -P) || exit 1
# everything that a run needs, before anything is built
for t in tar sed awk grep diff comm unzip du sort wc mktemp; do command -v $t >/dev/null || { echo "delta_check: $t is not installed" >&2; exit 1; }; done
command -v "$J" >/dev/null || { echo "delta_check: no java ($J); set JAVA_HOME" >&2; exit 1; }
[ -d "$project" ] || { echo "delta_check: no project directory $project" >&2; exit 1; }
[ -f "$cpfile" ] || { echo "delta_check: no class path file $cpfile (lein classpath > FILE)" >&2; exit 1; }
# which of the named namespaces the class path lacks, and which of its jars are missing (in Java: Clojure would run user.clj)
want=${preload:-nrepl.server,cider.nrepl}
found=$(cd "$project" && "$J" -cp "$(cat "$cpfile")" "$T/Lacks.java" $(echo "$want" | tr , ' ') 2>&1) ||
  { echo "delta_check: the check of the class path in $cpfile failed (JDK 27 needed):" >&2; echo "$found" | tail -5 >&2; exit 1; }
bad=$(echo "$found" | sed -n 's/^jar //p' | head -3)
[ -z "$bad" ] || { echo "delta_check: the class path names jars that do not exist, e.g. $bad (run lein deps, or lein classpath again)" >&2; exit 1; }
if [ -n "$preload" ]; then
  bad=$(echo "$found" | sed -n 's/^lacks //p' | tr '\n' ' ')
  [ -z "$bad" ] || { echo "delta_check: --preload names namespaces that are not on the class path: $bad" >&2; exit 1; }
else preload=$(echo "$found" | sed -n 's/^has //p' | tr '\n' , | sed 's/,$//')
fi
[ -z "$file" ] || [ -f "$project/$file" ] || { echo "delta_check: no file $project/$file (--file is relative to the project)" >&2; exit 1; }
project=$(cd "$project" && pwd) || exit 1
[ -n "$work" ] || work=$(mktemp -d "${TMPDIR:-/tmp}/delta-check.XXXXXX") || exit 1
mkdir -p "$work" && work=$(cd "$work" && pwd) || exit 1
P=$work/proj
if [ ! -d "$P" ]; then mkdir "$P" && (cd "$project" && tar cf - --exclude .git .) | (cd "$P" && tar xf -) || exit 1; fi
cp=; while IFS= read -r line || [ -n "$line" ]; do cp=$cp$line; done < "$cpfile"
cp=$(printf '%s\n' "$cp" | sed -e "s#$project/#$P/#g" -e "s#$project:#$P:#g" -e "s#$project\$#$P#" -e "s#$phys/#$P/#g" -e "s#$phys:#$P:#g" -e "s#$phys\$#$P#")
printf '%s\n' "$cp" > "$work/cp.txt"
opts=(--project "$P" --cache "$work/cache" --cp-file "$work/cp.txt" --preload "$preload")

TIMEFORMAT='%R %U %S'
timed() {       # LOG command...; sets wall and cpu (seconds, children included)
  local log=$1 r; shift
  { time "$@" > "$log" 2>&1; r=$?; } 2> "$work/time"
  read -r wall u s < "$work/time"
  cpu=$(echo "$u $s" | awk '{printf "%.1f", $1+$2}')
  return $r
}
newest() { ls -td "$work"/cache/images/*/gen-* | head -1; }

echo "copy, cache and logs: $work"
CLJ_IMAGE_DELTA=0 timed "$work/base.log" "$CI" build "${opts[@]}" || { tail -20 "$work/base.log"; echo "base build failed"; exit 1; }
base=$(newest)
units=$(wc -l < "$base/image.keys"); units=${units// /}
classes=$(unzip -l "$base/image.jar" | tail -1 | awk '{print $2}')
echo "whole image: wall $wall s, CPU $cpu s, $units units, $classes classes, $(du -sk "$base" | awk '{print int($1/1024)}') MB"

# the project's files in load order
: > "$work/files"
while read -r key unit; do
  IFS=:; for d in $cp; do
    case $d in *.jar) continue;; /*) ;; *) d=$P/$d;; esac
    for e in clj cljc; do
      if [ -f "$d/$unit.$e" ]; then case $d/ in "$P"/*) echo "${d#"$P"/}/$unit.$e" >> "$work/files"; break 2;; esac; fi
    done
  done
  unset IFS
done < "$base/image.keys"
n=$(wc -l < "$work/files"); n=${n// /}
[ "$n" -gt 0 ] || { echo "no project file is in the image: name your namespaces with --preload"; exit 1; }
pick() {       # $1 = percent; sets file
  local i
  if [ -n "$onefile" ]; then
    file=$onefile; i=$(grep -n -x -F "$file" "$work/files" | cut -d: -f1)
  else
    i=$(( (n * $1 + 99) / 100 )); [ $i -ge 1 ] || i=1; [ $i -le $n ] || i=$n
    file=$(sed -n "${i}p" "$work/files")
  fi
  echo "editing $file (file ${i:-?} of $n project files in load order)"
  [ -f "$P/$file" ] || { echo "no file $P/$file"; exit 1; }
}

# $1 = compile|write: build, kill the script and its JVM at that point, check what is left
killed() {
  local point=$1 k=$2 pid g= i=0 b before left=
  before=$(cd "$base" && cksum image.jar image.idx image.cls app.aot meta)
  set -m; "$CI" build "${opts[@]}" > "$work/$k.kill-$point" 2>&1 & pid=$!; set +m
  while [ $i -lt 3000 ] && kill -0 $pid 2>/dev/null; do
    if [ -z "$g" ]; then
      for b in "$work"/cache/images/*/gen-*/builder; do [ -f "$b" ] && [ "$(cat "$b")" = $pid ] && g=${b%/builder}; done
    fi
    case $point in
      compile) grep -q '^compile ' "$work/$k.kill-$point" && break;;
      write) [ -n "$g" ] && { [ -f "$g/delta.bin" ] || [ -f "$g/image.jar" ]; } && break;;
    esac
    sleep 0.05; i=$((i+1))
  done
  kill -9 -- -$pid 2>/dev/null || { echo "$k: kill at $point: the build had ended before"; wait $pid 2>/dev/null; return 0; }
  wait $pid 2>/dev/null
  [ -z "$g" ] || [ ! -f "$g/meta" ] || left="; it had published before the kill"
  if [ "$(cd "$base" && cksum image.jar image.idx image.cls app.aot meta)" = "$before" ]; then b="whole image unchanged"
  else b="WHOLE IMAGE CHANGED"; fail=1; fi
  result="not compared"
  if [ -n "$state" ]; then compare $k-killed-$point 'changed file' || fail=1; fi
  echo "$k: killed while it did $point: $b$left; start after it: $result"
  killedgens="$killedgens $g"
}

add() {
  case $1 in
    function) echo '(defn delta-probe-fn [x] (+ x 41)) (def delta-probe-fv (delta-probe-fn 1))';;
    macro)    echo "(defmacro delta-probe-m [x] (list 'clojure.core/+ x 7)) (def delta-probe-mv (delta-probe-m 2))";;
    record)   echo '(defrecord DeltaProbeR [a b]) (def delta-probe-rv (:b (->DeltaProbeR 1 2)))';;
    protocol) echo '(defprotocol DeltaProbeP (delta-probe-pm [x])) (extend-protocol DeltaProbeP Long (delta-probe-pm [x] (inc x))) (def delta-probe-pv (delta-probe-pm 1))';;
  esac
}

fail=0
compare() {     # sets result
  local d=$work/$1 m
  mkdir -p "$d"
  dump="(load-file \"$T/state_dump.clj\")"
  (cd "$P" && "$J" -Xss4m "-Dimg.dump=$d/source.txt" "-Dimg.dump-require=$preload" ${calls:+-Dimg.calls=true} "-Dimg.dump-prefix=$calls" \
     -cp "$cp" clojure.main -e "$dump") > "$d/source.log" 2>&1 </dev/null
  CLJ_IMAGE_JVM_OPTS="-Dimg.dump=$d/image.txt -Dimg.dump-require=$preload ${calls:+-Dimg.calls=true} -Dimg.dump-prefix=$calls" \
     "$CI" start "${opts[@]}" -- -e "$dump" > "$d/image.log" 2>&1 </dev/null
  if [ ! -s "$d/source.txt" ] || [ ! -s "$d/image.txt" ]; then result="FAILED (no dump, see $d)"; return 1; fi
  for m in source image; do grep -E '^(WARNING|Reflection warning|Boxed math)' "$d/$m.log" | sort > "$d/$m.warn"; done
  diff "$d/source.txt" "$d/image.txt" > "$d/state.diff"
  diff "$d/source.warn" "$d/image.warn" > "$d/warn.diff"
  local a b
  a=$(wc -l < "$d/state.diff"); b=$(wc -l < "$d/warn.diff"); a=${a// /}; b=${b// /}
  # a whole image can differ from source in harmless ways (generated names); what counts is what this one adds
  local m2
  for m2 in state warn; do grep '^[<>]' "$d/$m2.diff" | sed 's/[0-9]\{4,\}/N/g' | sort > "$d/$m2.lines"; done
  result="state: $(grep -c . "$d/image.txt") lines, $a diff lines from source, warnings $b"
  if [ "$1" != unchanged ] && [ -f "$work/unchanged/state.lines" ]; then
    a=$(comm -13 "$work/unchanged/state.lines" "$d/state.lines" | wc -l); b=$(comm -13 "$work/unchanged/warn.lines" "$d/warn.lines" | wc -l)
    a=${a// /}; b=${b// /}
    result="$result; NEW against the unchanged whole image: state $a, warnings $b"
  fi
  if grep '^clj-image:' "$d/image.log" | grep -v -q "${2:-nothing-is-expected}"; then result="$result; $(grep '^clj-image:' "$d/image.log" | head -1)"; a=x; fi
  [ "$a$b" = 00 ]
}

if [ -n "$state" ]; then compare unchanged; echo "unchanged (whole image): $result"; fi
onefile=$file
[ -z "$onefile" ] || at=0
for pos in $(echo "$at" | tr , ' '); do
pick $pos
cp "$P/$file" "$work/original"
for k in $kinds; do
  cp "$work/original" "$P/$file"; { echo; add $k; } >> "$P/$file"
  killedgens=
  [ -z "$dokill" ] || { killed compile $k; killed write $k; }
  if ! timed "$work/$k.log" "$CI" build "${opts[@]}"; then tail -20 "$work/$k.log"; echo "$k: BUILD FAILED"; fail=1; continue; fi
  g=$(newest)
  if [ -f "$g/delta.bin" ]; then
    what="delta $(unzip -l "$g/delta.bin" | tail -1 | awk '{print $2}') classes, $(wc -c < "$g/delta.bin" | awk '{printf "%.1f", $1/1048576}') MB"
  else what="whole image (no delta)"; fi
  what="$what, $(grep -c '^compile ' "$work/$k.log") units recompiled"
  for g2 in $killedgens; do [ ! -d "$g2" ] || [ -f "$g2/meta" ] || { echo "$k: LEFTOVER $g2"; fail=1; }; done
  line="$k: build wall $wall s, CPU $cpu s, $what"
  s=$(sed -n 's/^clj-image: build JVM seconds: //p' "$work/$k.log")
  [ -z "$s" ] || line="$line (in the build JVM: $s)"
  timed "$work/$k.start" "$CI" start "${opts[@]}" -- -e nil </dev/null || { line="$line; START FAILED"; fail=1; }
  line="$line; start $wall s"
  if [ -n "$state" ]; then compare $k || fail=1; line="$line; $result"; fi
  echo "$line"
done
cp "$work/original" "$P/$file"
done
exit $fail
