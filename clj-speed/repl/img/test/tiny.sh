# sourced by the soft_adversarial / jar tests. tiny_case NAME PROBE: project in $W/NAME/src is built, $W/NAME/v2 is copied
# over it, and the image (no AOT cache) and a source load of the edited project must print the same for PROBE.
CLJ_JARS=${CLJ_JARS:-$(tr ':' '\n' < /workspace/bench/cp-small.txt | grep -E '/(clojure|spec\.alpha|core\.specs\.alpha)-[0-9.]+\.jar$' | paste -sd: -)}
TFAIL=0
tiny_case() {
  local d="$W/$1" probe="$2" o="$W/$1/out" f
  mkdir -p "$o"; rm -rf "$o/store"
  f="-Xss4m --add-opens=java.base/jdk.internal.loader=ALL-UNNAMED -Dimg.dirs=$d/src -Dimg.idx=$o/image.idx -Dimg.preload="
  if ! java $f -Dimg.build=true -cp "$o/img.jar:$CLJ_JARS${LIBS:+:$LIBS}" img.Boot build "$o/store" "$o" > "$d/build.log" 2>&1; then echo "$1: BUILD FAILED"; tail -5 "$d/build.log"; TFAIL=1; return; fi
  [ -d "$d/v2" ] && cp -R "$d/v2/." "$d/src/"
  java -Xss4m -cp "$d/src:$CLJ_JARS${LIBS:+:$LIBS}${ADDED:+:$ADDED}" clojure.main -e "$probe" > "$d/source.out" 2>&1
  java $f -cp "$o/img.jar:$o/image.jar:$CLJ_JARS${LIBS:+:$LIBS}${ADDED:+:$ADDED}" img.Boot run -e "$probe" > "$d/image.raw" 2>&1
  grep -v '^clj-image:' "$d/image.raw" > "$d/image.out"
  if cmp -s "$d/source.out" "$d/image.out"; then echo "$1: ok  $(grep -o '[0-9]* of [0-9]* load units from source' "$d/image.raw")"
  else echo "$1: DIFFERS  $(grep -o '[0-9]* of [0-9]* load units from source' "$d/image.raw")"; diff "$d/source.out" "$d/image.out" | head -8; TFAIL=1; fi
}
# file CASE PATH: writes stdin to $W/CASE/PATH
file() { mkdir -p "$(dirname "$W/$1/$2")"; cat > "$W/$1/$2"; }
tiny_tool() { local c; for c in "$@"; do mkdir -p "$W/$c/out"; "$H/build.sh" "$CLJ_JARS" "$W/_tool" > /dev/null 2>&1; cp "$W/_tool/img.jar" "$W/$c/out/"; done; }
