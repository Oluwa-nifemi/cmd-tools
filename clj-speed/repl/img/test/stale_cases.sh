#!/bin/bash
# stale_cases.sh PATH/TO/clj-image : four invented projects where an image start after an edit gives another answer than a load from source.
# Each case: build an image, edit one file, start from the image and from source, compare. bash 3.2 + BSD tools; clojure 1.12.7 in ~/.m2.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image" >&2; exit 2; }
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/stale.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT; fail=0
new() { mkdir -p "$T/$1/src"; cd "$T/$1" || exit 2; }
run() {      # NAME FORM : the edit has been written to edit.sh
  "$I" build --cache "$T/cache-$1" --cp "src:$JARS" --preload "" > build.log 2>&1 || { echo "$1: build failed"; tail -5 build.log; fail=1; return; }
  sh ./edit.sh
  img=$("$I" start --cache "$T/cache-$1" --cp "src:$JARS" --preload "" -- -e "$2" 2> start.err)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(require 'user)" -e "$2")
  if [ "$img" = "$src" ]; then echo "ok    $1  $src"; else echo "STALE $1  image: $img  source: $src   $(grep 'changed file' start.err)"; fail=1; fi
}
new memo_resource      # a macro reads a resource through a memoized fn: only the first unit that expands it does the read
echo old > src/r.txt; echo '(ns user (:require b c))' > src/user.clj
echo '(ns m (:require [clojure.java.io :as io])) (def read-it (memoize (fn [n] (slurp (io/resource n))))) (defmacro value [] (read-it "r.txt"))' > src/m.clj
echo '(ns b (:require m)) (defn v [] (m/value))' > src/b.clj; echo '(ns c (:require m)) (defn v [] (m/value))' > src/c.clj
echo 'echo new > src/r.txt' > edit.sh; run memo_resource '(prn [(b/v) (c/v)])'

new registry           # a file fills a registry when it loads, a macro of another file reads it; no require between the two users
echo '(ns user (:require d b))' > src/user.clj; echo '(ns r) (def reg (atom #{})) (defmacro known [] (vec (sort @reg)))' > src/r.clj
echo '(ns d (:require r)) (swap! r/reg conj :old)' > src/d.clj; echo '(ns b (:require r)) (defn v [] (r/known))' > src/b.clj
echo "echo '(ns d (:require r)) (swap! r/reg conj :new)' > src/d.clj" > edit.sh; run registry '(prn (b/v))'

new hidden_refer       # a macro expands to a refer of everything; a later macro asks for a name that is added by the edit
echo '(ns user (:require b))' > src/user.clj; echo '(ns a) (defn one [] 1)' > src/a.clj
echo "(ns m) (defmacro all-of [n] (list 'clojure.core/refer (list 'quote n)))" > src/m.clj
echo "(ns b (:require m a)) (m/all-of a) (defmacro has [] (boolean (ns-resolve 'b 'two))) (defn v [] (has))" > src/b.clj
echo "echo '(defn two [] 2)' >> src/a.clj" > edit.sh; run hidden_refer '(prn (b/v))'

new count_refers       # a macro counts the names that a :use brought, without looking up any of them
echo '(ns user (:require b))' > src/user.clj; echo '(ns a) (defn one [] 1)' > src/a.clj
echo "(ns b (:use a)) (defmacro n [] (count (filter #(= \"a\" (str (:ns (meta %)))) (vals (ns-refers 'b))))) (defn v [] (n))" > src/b.clj
echo "echo '(defn two [] 2)' >> src/a.clj" > edit.sh; run count_refers '(prn (b/v))'
exit $fail
