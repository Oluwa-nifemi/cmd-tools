#!/bin/bash
# exact_rebuild.sh PATH/TO/clj-image : the four stale shapes, each: build, edit, start, rebuild, start, second edit, start, rebuild, start,
# undo everything, start. Every start is compared with a load from source. After a rebuild the image must be exact. bash 3.2 + BSD tools.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image" >&2; exit 2; }; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/exact.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT; fail=0
new() { mkdir -p "$T/$1/src"; cd "$T/$1" || exit 2; name=$1; }
build() { "$I" build --cache "$T/cache-$name" --cp "src:$JARS" --preload "" > build.log 2>&1 || { echo "FAIL  $name: build"; tail -5 build.log; fail=1; }; }
cmp_() {     # STEP EXACT FORM
  local img src line
  img=$("$I" start --cache "$T/cache-$name" --cp "src:$JARS" --preload "" -- -e "$3" 2> start.err)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(require 'user)" -e "$3")
  line=$(grep '^clj-image' start.err)
  if [ "$img" != "$src" ]; then echo "STALE $name, $1: image $img source $src ($line)"; fail=1
  elif [ "$2" = exact ] && [ -n "$line" ]; then echo "FAIL  $name, $1: not exact: $line"; fail=1
  else echo "ok    $name, $1: $src ${line:+($line)}"; fi
}
steps() {    # FORM
  cp -R src orig; build; cmp_ "no edit" exact "$1"
  edit1; cmp_ "edit" any "$1"; build; cmp_ "edit, rebuilt" exact "$1"
  edit2; cmp_ "second edit" any "$1"; build; cmp_ "second edit, rebuilt" exact "$1"
  rm -rf src; cp -R orig src; cmp_ "undone" any "$1"; build; cmp_ "undone, rebuilt" exact "$1"
}
new memo_resource
echo old > src/r.txt; echo '(ns user (:require b c))' > src/user.clj
echo '(ns m (:require [clojure.java.io :as io])) (def read-it (memoize (fn [n] (slurp (io/resource n))))) (defmacro value [] (read-it "r.txt"))' > src/m.clj
echo '(ns b (:require m)) (defn v [] (m/value))' > src/b.clj; echo '(ns c (:require m)) (defn v [] (m/value))' > src/c.clj
edit1() { echo new > src/r.txt; }; edit2() { echo newer > src/r.txt; }; steps '(prn [(b/v) (c/v)])'

new registry
echo '(ns user (:require d b))' > src/user.clj; echo '(ns r) (def reg (atom #{})) (defmacro known [] (vec (sort @reg)))' > src/r.clj
echo '(ns d (:require r)) (swap! r/reg conj :old)' > src/d.clj; echo '(ns b (:require r)) (defn v [] (r/known))' > src/b.clj
edit1() { echo '(ns d (:require r)) (swap! r/reg conj :new)' > src/d.clj; }; edit2() { echo '(ns d (:require r)) (swap! r/reg conj :newer)' > src/d.clj; }; steps '(prn (b/v))'

new hidden_refer
echo '(ns user (:require b))' > src/user.clj; echo '(ns a) (defn one [] 1)' > src/a.clj
echo "(ns m) (defmacro all-of [n] (list 'clojure.core/refer (list 'quote n)))" > src/m.clj
echo "(ns b (:require m a)) (m/all-of a) (defmacro has [] [(boolean (ns-resolve 'b 'two)) (boolean (ns-resolve 'b 'three))]) (defn v [] (has))" > src/b.clj
edit1() { echo '(defn two [] 2)' >> src/a.clj; }; edit2() { echo '(defn three [] 3)' >> src/a.clj; }; steps '(prn (b/v))'

new count_refers
echo '(ns user (:require b))' > src/user.clj; echo '(ns a) (defn one [] 1)' > src/a.clj
echo "(ns b (:use a)) (defmacro n [] (count (filter #(= \"a\" (str (:ns (meta %)))) (vals (ns-refers 'b))))) (defn v [] (n))" > src/b.clj
edit1() { echo '(defn two [] 2)' >> src/a.clj; }; edit2() { echo '(defn three [] 3)' >> src/a.clj; }; steps '(prn (b/v))'

new expansion_state   # expanding a macro changes state that a macro of a later file reads; the edit is in an unrelated later file
echo '(ns user (:require b c e))' > src/user.clj
echo '(ns r) (def seen (atom [])) (defmacro note [x] (swap! seen conj x) x) (defmacro noted [] (vec @seen))' > src/r.clj
echo '(ns b (:require r)) (defrecord R []) (def v (r/note 1))' > src/b.clj; echo '(ns c (:require b)) (def w (r/note 2)) (def r? (instance? b.R (b/->R)))' > src/c.clj
echo '(ns e (:require r)) (def all (r/noted))' > src/e.clj
edit1() { echo '(def x 1)' >> src/e.clj; }; edit2() { echo '(def x 2)' >> src/c.clj; }; steps '(prn [e/all c/r? @r/seen])'
exit $fail
