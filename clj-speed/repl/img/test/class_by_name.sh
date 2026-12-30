#!/bin/bash
# img/test/class_by_name.sh [TOOL]: a record is edited (only a method, so serialized data stays readable); code of a file that did not change
# and comes from the image finds its class by name: java serialization, Class/forName with a loader, .loadClass, eval in a thread of the JDK's
# common pool. After the edit, after the next build, and after a definition at the REPL it must be the class that source finds. The JVM's
# application loader still has the image's class of that name. Through the context loader of a thread that has the application loader, source finds
# nothing: there the image may find the class, but only the right one (:fine). bash 3.2 + BSD tools. TEST_DIR for the files.
T=${1:-$(cd "$(dirname "$0")/.." && pwd)/bin/clj-image}
export CLJ_IMAGE_DELTA_MAX=${CLJ_IMAGE_DELTA_MAX:-100}
case $T in /*) ;; *) T=$PWD/$T ;; esac
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-byname}; rm -rf "$W"; mkdir -p "$W/p/src"; cd "$W/p" || exit 1
M=${M2:-$HOME/.m2/repository}
CP="src:$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar"
echo '(ns user (:require a b c))' > src/user.clj
cat > src/a.clj <<'EOF'
(ns a (:import (java.io ObjectInputStream ObjectOutputStream ByteArrayInputStream ByteArrayOutputStream)))
(defn freeze [x] (let [o (ByteArrayOutputStream.)] (.writeObject (ObjectOutputStream. o) x) (.toByteArray o)))
(defn thaw [b] (.readObject (ObjectInputStream. (ByteArrayInputStream. b))))
(defn named [n] (Class/forName n false (.getClassLoader (class thaw))))
(defn loaded [n] (.loadClass (.getClassLoader (class thaw)) n))
(defn context [n] (.loadClass (.getContextClassLoader (Thread/currentThread)) n))
(defn context3 [n] (Class/forName n true (.getContextClassLoader (Thread/currentThread))))
(defn pooled [f] @(java.util.concurrent.CompletableFuture/supplyAsync (reify java.util.function.Supplier (get [_] (f)))))
(defn attempt [f] (try (f) (catch Throwable e (class e))))
(def early (mapv #(attempt (fn [] (% "b.R"))) [named loaded context3]))
EOF
b() { cat > src/b.clj <<EOF
(ns b) (defprotocol P (m [_])) (defrecord R [x] P (m [_] $1) Object (toString [_] "$1")) (deftype D [x] Object (toString [_] "$1")) (defn arr [] (into-array R [(->R 1)]))
$2
EOF
}
b :old '(deftype Gone [x])'
cat > src/c.clj <<'EOF'
(ns c (:require a b) (:import (b R)))
(defn kinds [] (let [r (b/->R 1) one (fn [f] (a/attempt #(let [c (f "b.R")] [(identical? c (class (b/->R 1))) (str (.newInstance ^java.lang.reflect.Constructor (first (filter (fn [^java.lang.reflect.Constructor k] (= 1 (.getParameterCount k))) (.getConstructors ^Class c))) (object-array [1])))])))
                     t (fn [] (a/attempt #(let [o (a/thaw (a/freeze (b/->R 1)))] [(= o (b/->R 1)) (b/m o) (str o)])))
                     ar (fn [] (a/attempt #(let [o (a/thaw (a/freeze (b/arr)))] [(= (seq o) (seq (b/arr))) (identical? (class o) (class (b/arr)))])))
                     ev (fn [] (a/attempt #(str (eval '(b.R. 1)))))]
  [:thaw (t) (a/pooled t) :array (ar) (a/pooled ar) :named (one a/named) (one a/loaded) :context (let [x (one a/context3)] (if (or (= ClassNotFoundException x) (first x)) :fine x))
   :eval (ev) (a/pooled ev) :prim (seq (a/thaw (a/freeze (int-array [1 2])))) (a/thaw (a/freeze Long/TYPE)) (a/thaw (a/freeze [1 "a" :k 'b]))
   :gone (a/attempt #(do (a/named "b.Gone") :found)) (a/attempt #(do (a/loaded "b.Gone") :found))]))
EOF
fail=0
one() {   # NAME FORM...
  n=$1; shift; f=(); for x in "$@"; do f=("${f[@]}" -e "$x"); done
  "$T" start --cache "$W/cache" --cp "$CP" --preload "" -- "${f[@]}" -e "(prn a/early)" -e "(prn (c/kinds))" -e "(shutdown-agents)" 2> "$W/$n.err" | tail -2 > "$W/$n.img"
  "${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "$CP" clojure.main -e "(require 'user)" "${f[@]}" -e "(prn a/early)" -e "(prn (c/kinds))" -e "(shutdown-agents)" 2> "$W/$n.src.err" | tail -2 > "$W/$n.src"
  if [ -s "$W/$n.src" ] && cmp -s "$W/$n.img" "$W/$n.src" && ! grep -q 'no image' "$W/$n.err"; then echo "ok    $n"; else echo "FAIL  $n"; diff "$W/$n.img" "$W/$n.src"; head -3 "$W/$n.err"; fail=1; fi
}
build() { "$T" build --cache "$W/cache" --cp "$CP" --preload "" > "$W/build.log" 2>&1 || { tail -5 "$W/build.log"; exit 1; }; }
build; one exact
one at_the_repl "(in-ns 'b)" '(defrecord R [x] P (m [_] :repl) Object (toString [_] "repl"))' "(in-ns 'user)"
b :new; one edited; build; one rebuilt
# delta images (rebuilt is one: CLJ_IMAGE_DELTA_MAX): a definition at the REPL on a delta start, and a class that only the delta has
one delta_repl "(in-ns 'b)" '(defrecord R [x] P (m [_] :repl) Object (toString [_] "repl"))' "(in-ns 'user)"
b :new '(defrecord Fresh [y])'; build
one delta_new '(prn (mapv (fn [f] (a/attempt #(str (f "b.Fresh")))) [a/named a/loaded a/context3]))' '(prn (a/attempt #(str (class (a/thaw (a/freeze (eval (quote (b.Fresh. 1)))))))))'
cat "$W/rebuilt.src" | cut -c1-400
exit $fail
