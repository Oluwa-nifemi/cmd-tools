#!/bin/bash
# reload_parses.sh: clj-reload parses every Clojure file of the project when it loads. The image must supply the parses of all of them,
# also of files that nothing loads (tests), and never one of a file that has changed. bash 3.2 + BSD tools.
# Needs in ~/.m2: clojure 1.12.7 with its two spec jars, and any clj-reload 0.7 or later.
HERE=$(cd "$(dirname "$0")" && pwd); I=$HERE/../bin/clj-image; M=${M2:-$HOME/.m2/repository}
T=$(mktemp -d "${TMPDIR:-/tmp}/reload-parses.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT
JARS=$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar
for a in org/clojure/spec.alpha org/clojure/core.specs.alpha io/github/tonsky/clj-reload; do
  j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing: $M/$a" >&2; exit 2; }; JARS=$JARS:$j
done
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
P=$T/p; mkdir -p "$P/src/demo" "$P/dev" "$P/test/demo"; cd "$P" || exit 2
echo '(ns demo.core (:require [clojure.string :as str])) (defonce state (atom 0)) (defn hi [x] (str/upper-case x))' > src/demo/core.clj
echo '(ns demo.core-test (:require [demo.core :as c])) (defonce kept 1) (defn t [] (c/hi "x"))' > test/demo/core_test.clj
echo '(ns user (:require [clj-reload.core :as r] [demo.core])) (r/init {:dirs ["src" "dev" "test"]})' > dev/user.clj
touch -t 202001010000 src/demo/core.clj test/demo/core_test.clj dev/user.clj
SHOW='(prn (into (sorted-map) (for [[n m] (:namespaces (deref (deref (resolve (quote clj-reload.core/*state)))))] [n (into (sorted-map) (update-vals (dissoc m :meta) (fn [v] (if (map? v) (into (sorted-map) (update-vals v (fn [x] (if (map? x) (into (sorted-map) x) x)))) (if (set? v) (sort (map str v)) v)))))])))'
image() { CLJ_IMAGE_JVM_OPTS=-Dimg.log=true "$I" start --cache "$T/c" --cp "dev:test:src:$JARS" --preload "" -- -e "$SHOW" 2>"$T/err"; }
source_() { "${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "dev:test:src:$JARS" clojure.main -e "$SHOW"; }
fail=0
check() { if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1: got [$2] want [$3]"; fail=1; fi; }
used() { sed -n 's/.*clj-reload: \([0-9]*\) parsed files from the image.*/\1/p' "$T/err"; }
"$I" build --cache "$T/c" --cp "dev:test:src:$JARS" --preload "" >"$T/build.log" 2>&1 || { cat "$T/build.log"; exit 1; }
a=$(image); check "3 files, parsed twice each, all from the image" "$(used)" 6; check "state as from source" "$a" "$(source_)"
touch src/demo/core.clj test/demo/core_test.clj dev/user.clj
a=$(image); check "files written just before the start (a new worktree): from the image" "$(used)" 6
echo '(ns demo.core-test (:require [demo.core :as c] [clojure.set])) (defonce other 2)' > test/demo/core_test.clj; touch -t 202001010000 test/demo/core_test.clj
a=$(image); check "a changed test file (old time stamp) is parsed again" "$(used)" 4; check "state as from source after the edit" "$a" "$(source_)"
case $a in *other*) echo "PASS the new content is seen";; *) echo "FAIL the new content is not seen: $a"; fail=1;; esac
echo '(ns demo.new-test)' > test/demo/new_test.clj; touch -t 202001010000 test/demo/new_test.clj
a=$(image); check "state as from source with a new file" "$a" "$(source_)"
rm test/demo/core_test.clj
a=$(image); check "state as from source without a file" "$a" "$(source_)"
exit $fail
