#!/bin/bash
# img/test/constants.sh TOOL: objects that a macro puts into code. The image must give the same types as source; what cannot be made
# again makes its unit come from source, not the build fail. bash 3.2 + BSD tools. TEST_DIR for the files.
T=${1:-$(cd "$(dirname "$0")/.." && pwd)/bin/clj-image}
case $T in /*) ;; *) T=$PWD/$T ;; esac
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-constants}; rm -rf "$W"; mkdir -p "$W/p/src/acme"; cd "$W/p" || exit 1
M=${M2:-$HOME/.m2/repository}
echo "src:$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar" > cp.txt
echo "(ns user (:require [acme.colls] [acme.odd] [acme.closure] [acme.comp] [acme.after]))" > src/user.clj
cat > src/acme/colls.clj <<'EOF'
(ns acme.colls)
(defmacro q [form] (list 'quote (eval form)))
(def sm (q (sorted-map :b 2 :a 1 :c 3)))
(defn smf [] (q (sorted-map :b 2 :a 1)))
(def nested {:x (q [(sorted-set 3 1 2) (sorted-map "b" #{1} "a" (sorted-map 1 2))])})
(def with-var (q (sorted-map 2 #'clojure.core/map 1 #'clojure.core/inc)))
(def entry (q (first {:k :v})))
(def queue (q (into clojure.lang.PersistentQueue/EMPTY [3 1 2])))
(def big (q (apply array-map (range 40))))
(def small (q (array-map 3 4 1 2)))
(def hash (q (into {} (map vector (range 30) (range)))))
(def empties (q [(sorted-map) (sorted-set) clojure.lang.PersistentQueue/EMPTY {} [] #{} ()]))
(def metas (q [(with-meta (sorted-map 1 2) {:m 1}) (with-meta [1 2] {:line 5 :column 6}) (with-meta [1] {:line 5 :x 1})]))
(def ^{:info (q (sorted-map 2 1 1 2))} described 1)
(def v (q (with-meta [1 2] {:line 5 :column 6})))
EOF
cat > src/acme/odd.clj <<'EOF'
(ns acme.odd)
(def nums [1.5M 10N 1/3 \a #"a+" #uuid "00000000-0000-0000-0000-000000000001" #inst "2020-01-01"])
(defmacro flt [] (float 0.1))
(def f (flt))
(defmacro sh [] (list 'quote (short 3)))
(def s (sh))
(defmacro core-fn [] (list inc 4))
(def five (core-fn))
(defn sub [] 1)
(defmacro sv [] (list 'quote (subvec [1 2 3 4] 1 3)))
(def part (count (sv)))
EOF
cat > src/acme/closure.clj <<'EOF'
(ns acme.closure)
(defmacro emb [] (let [n 41] (list (fn [] (inc n)))))
(def v (emb))
EOF
cat > src/acme/comp.clj <<'EOF'
(ns acme.comp)
(defmacro qs [] (list 'quote (sorted-map-by > 1 :a 3 :c 2 :b)))
(def m (qs))
EOF
cat > src/acme/after.clj <<'EOF'
(ns acme.after (:require [acme.closure :as c] [acme.comp :as k]))
(def both [c/v (keys (assoc k/m 9 :z))])
EOF
cat > probe.clj <<'EOF'
(defn show [x] (cond (instance? java.util.regex.Pattern x) (str x) (map-entry? x) [:entry (key x) (val x)] (coll? x) [(let [c (class x)] (if (seq? x) :seq (symbol (.getName c)))) (sorted? x) (meta x) (mapv show x)] :else [x (class x)]))
(doseq [n '[acme.colls acme.odd acme.closure acme.comp acme.after] [s v] (sort-by key (ns-interns n)) :when (not (:macro (meta v)))]
  (prn s (show (if (fn? @v) (@v) @v))))
(prn :more (keys (assoc acme.colls/sm :aa 0)) (seq (conj acme.colls/queue 9)) (subseq acme.colls/sm >= :b) (show (:info (meta #'acme.colls/described))))
(prn :loaded (count (filter #(.startsWith (str (ns-name %)) "acme") (all-ns))))
(System/exit 0)
EOF
run() { ( perl -e 'alarm shift; exec @ARGV' "$@" ) 2>&1; }
run 280 "$T" build --cache "$W/cache" --cp-file cp.txt > "$W/build.log" || { echo "FAIL build (code $?)"; tail -n 8 "$W/build.log"; exit 1; }
grep 'NOT COMPILED' "$W/build.log"
run 60 "$T" start --cache "$W/none" --cp-file cp.txt -- -i probe.clj | grep -v '^clj-image' > "$W/source"
run 60 "$T" start --cache "$W/cache" --cp-file cp.txt -- -i probe.clj > "$W/image"
if grep -q '^:loaded 5' "$W/source" && cmp -s "$W/source" "$W/image"; then echo "ok   constants made by macros"; else echo "FAIL"; diff "$W/source" "$W/image"; exit 1; fi
[ "$(grep -c 'NOT COMPILED' "$W/build.log")" = 2 ] && echo "ok   2 units left to source" || { echo "FAIL units left to source"; exit 1; }
