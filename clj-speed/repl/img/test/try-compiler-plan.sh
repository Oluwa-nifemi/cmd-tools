#!/bin/bash
# try-compiler-plan.sh: self-check of the fixes for the VerifyError, the plan header, the relative path and units that cannot
# be compiled. Needs JDK 27 (JAVA_HOME, or java_home on macOS) and curl if the three Clojure jars are not in ~/.m2.
# Writes only below a new temporary directory. Prints PASS or FAIL lines; exit status 0 if all pass.
HERE=$(cd "$(dirname "$0")/.." && pwd)
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
JAVA=${JAVA_HOME:+$JAVA_HOME/bin/}java
"$JAVA" -version 2>&1 | head -1; echo "bash $BASH_VERSION, $(uname -sm)"
T=$(mktemp -d "${TMPDIR:-/tmp}/clj-image-try.XXXXXX") || exit 1; T=$(cd "$T" && pwd -P); mkdir -p "$T/p/src" "$T/jars"
echo "working directory: $T"; cj=
for j in clojure/1.12.7/clojure-1.12.7 spec.alpha/0.5.238/spec.alpha-0.5.238 core.specs.alpha/0.4.74/core.specs.alpha-0.4.74; do
  f=$HOME/.m2/repository/org/clojure/$j.jar
  [ -f "$f" ] || { f=$T/jars/${j##*/}.jar; curl -fsSL -o "$f" "https://repo1.maven.org/maven2/org/clojure/$j.jar" || exit 1; }
  cj=$cj:$f
done
fail=0; check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got '$2', expected '$3'"; fail=1; fi; }
cat > "$T/p/src/user.clj" <<'EOF'
(ns user (:require odd uses-odd fine))
(defn g [x] x)
(defn f [{:keys [b]} z] (let [s (if (zero? (rand-int 2)) -1 1)] (g (* s (rand-int (int (* 0.1 b)))))))
EOF
echo '(ns odd) (defmacro lock [] (Object.)) (def a-lock (lock)) (defrecord Odd [x])' > "$T/p/src/odd.clj"
echo '(ns uses-odd (:require [odd]) (:import (odd Odd))) (defn mk [x] (Odd. x))' > "$T/p/src/uses_odd.clj"
echo '(ns fine) (defn ok [] :ok)' > "$T/p/src/fine.clj"
tab=$(printf '\t'); P=$T/x.plan
{ echo "leinlaunch-plan${tab}1"; echo "key${tab}k"; echo "cwd${tab}$T/p"
  for a in "$JAVA" -classpath @CP@ clojure.main -i @INIT@ -e '(println (user/f {:b 1} 1) (= (odd/->Odd 1) (uses-odd/mk 1)) (fine/ok) from-init)'; do echo "arg${tab}$a"; done
  echo "cp${tab}$T/p/src"; echo "$cj" | tr ':' '\n' | sed -e '/^$/d' -e "s/^/cp$tab/"
  echo "init${tab}/tmp/i.clj${tab}(def from-init 42)\\n"; echo "end${tab}x"; } > "$P"
(cd "$HERE/bin" && ./clj-image build --cache "$T/cache" --preload '' --plan "$P") > "$T/build.log" 2>&1
check "build from a plan file with a tab in the header, called by a relative path" $? 0
check "the unit that cannot be compiled is reported, the image exists" "$(grep -c 'not in the image.* odd ' "$T/build.log")" 1
o=$(CLJ_IMAGE_CACHE=$T/cache CLJ_IMAGE_JVM_OPTS=-Dimg.report=$T/report "$HERE/bin/clj-image" start --preload '' --plan "$P" 2> "$T/start.err" | tail -1)
check "start from the image" "$o" "0 true :ok 42"
check "units from source, of all" "$(cat "$T/report" 2>/dev/null)" "3 4"
[ $fail = 0 ] || { echo "--- build.log"; grep -v '^Picked up' "$T/build.log" | tail -20 | cut -c1-300; echo "--- start.err"; tail -10 "$T/start.err" | cut -c1-300; }
exit $fail
