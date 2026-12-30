#!/bin/bash
# img/test/specs.sh: the shortcut for the core macro specs (img.Specs) against spec itself. bash 3.2.
H=$(cd "$(dirname "$0")/.." && pwd); [ -f /workspace/tools/env.sh ] && . /workspace/tools/env.sh
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-specs}; rm -rf "$W"; mkdir -p "$W"
M=${M2:-$HOME/.m2/repository}
CLJ=$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar
"$H/build.sh" "$CLJ" "$W" > /dev/null 2>&1 || { echo "compiling the tool failed"; exit 1; }
fail=0
for seed in 1 2 3; do
  "${JAVA_HOME:+$JAVA_HOME/bin/}java" -Dseed=$seed -cp "$W/img.jar:$CLJ" clojure.main "$H/test/specs.clj" || fail=1
done
# another version of core.specs (here: one more byte in front of the jar's): the shortcut is off
mkdir -p "$W/other/clojure/core/specs"
{ unzip -p "$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar" clojure/core/specs/alpha.clj; echo; } > "$W/other/clojure/core/specs/alpha.clj"
"${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "$W/other:$W/img.jar:$CLJ" clojure.main -e "(macroexpand '(let [] 1))" \
  -e "(assert (not (img.Specs/valid #'let (seq '(clojure.core/let [a 1] a)))))" -e '(println "ok, off for another version")' || fail=1
exit $fail
