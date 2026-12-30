#!/bin/bash
# img/test/library_state.sh PATH/TO/clj-image : macros of potemkin, manifold, specter, telemere and clj-otel keep state while they are expanded. An image
# start has to end up with the same state as a load from source, also for what is defined again afterwards. bash 3.2.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image" >&2; exit 2; }; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
[ -f /workspace/tools/env.sh ] && . /workspace/tools/env.sh
M=${M2:-$HOME/.m2/repository}; CP=src
for a in org/clojure/clojure:1.12.7 org/clojure/spec.alpha org/clojure/core.specs.alpha org/clojure/tools.logging potemkin/potemkin riddley/riddley manifold/manifold \
         org/clj-commons/dirigiste org/clj-commons/primitive-math com/rpl/specter com/taoensso/truss com/taoensso/encore com/taoensso/telemere org/clojure/tools.reader com/github/steffan-westcott/clj-otel-api; do
  v=${a#*:}; [ "$v" = "$a" ] && v='*'; a=${a%%:*}
  j=$(ls -t "$M/$a"/$v/*.jar 2>/dev/null | grep -v 'sources\|javadoc' | head -1); [ -n "$j" ] || { echo "skipped: no $a in $M"; exit 0; }; CP=$CP:$j
done
T=$(mktemp -d "${TMPDIR:-/tmp}/libs.XXXXXX") || exit 2; trap 'rm -rf "$T"' EXIT; mkdir -p "$T/p/src/app"; cd "$T/p" || exit 2
cat > src/user.clj <<'E'
(ns user (:require [app.names] [manifold.stream] [manifold.deferred] [app.types] [app.paths] [app.signals]))
E
cat > src/app/names.clj <<'E'
(ns app.names (:import (java.io ObjectInputStream ObjectOutputStream ByteArrayInputStream ByteArrayOutputStream)))
(defn thaw [b] (.readObject (ObjectInputStream. (ByteArrayInputStream. b))))
(defn freeze [x] (let [o (ByteArrayOutputStream.)] (.writeObject (ObjectOutputStream. o) x) (.toByteArray o)))
(defn named [n] (Class/forName n false (.getClassLoader (class thaw))))
(defn loaded [n] (.loadClass (.getClassLoader (class thaw)) n))
E
cat > src/app/types.clj <<'E'
(ns app.types (:require [potemkin.types :as p]))
(p/deftype+ T [^long a b] clojure.lang.IDeref (deref [_] (if (> a 1) b "x\\y\"é")))
(p/defrecord+ R [a ^String b])
(p/defprotocol+ P (m [x]))
E
cat > src/app/paths.clj <<'E'
(ns app.paths (:require [com.rpl.specter :as s]))
(defn f [m k] (s/select [s/ALL (s/keypath k) even?] m))
(defn g [m] (s/transform [s/MAP-VALS s/ALL] inc m))
E
cat > src/app/signals.clj <<'E'
(ns app.signals (:require [taoensso.telemere :as t] [steffan-westcott.clj-otel.util :as u]))
(defn s [] (t/signal! {:level :info :limit [[1 1000]]}))
E
cat > "$T/check.clj" <<'E'
(require '[clojure.string :as str])
(defn norm [x] (binding [*print-meta* true *print-namespace-maps* false *print-length* nil *print-level* nil]
  (-> (pr-str x) (str/replace #"0x[0-9a-f]+" "0x") (str/replace #"([a-zA-Z#_*'-])_*[0-9]+" "$1N"))))
(defmacro p [n x] (list 'println n (list 'pr-str x)))
(defn deep [x] (cond (map? x) (into {} (for [[k v] x] [(deep k) (deep v)])) (seq? x) (apply list (map deep x)) (vector? x) (mapv deep x) :else x))
(let [b @potemkin.types/type-bodies]
  (p "types" (count b))
  (doseq [[k v] (sort-by (comp str key) b)] (println k (hash (norm (deep v))) (count (norm v)) (norm (meta k)))))
(def types ["manifold.stream.BufferedStream" "manifold.deferred.Deferred" "app.types.T" "app.types.R"])
(defmacro t [x] (list 'try x '(catch Throwable e (.getSimpleName (class e)))))
(defn names [] ; the class found by name; only once, since from source the JVM remembers for each class loader what it found first
  (let [T (resolve 'app.types/->T) R (resolve 'app.types/->R)]
    (p "by name" [(mapv #(t (identical? (class (T 1 2)) (% "app.types.T"))) [app.names/named app.names/loaded]) (mapv #(t (identical? (class (R 1 "2")) (% "app.types.R"))) [app.names/named app.names/loaded])
                  (t (let [r (R 1 "2") o (app.names/thaw (app.names/freeze r))] [(= r o) (identical? (class r) (class o)) (str o)]))])))
(def before (mapv #(Class/forName %) types))
(require 'app.types :reload) (require 'manifold.deferred :reload)
(p "loaded again, same types" (mapv (fn [c n] (identical? c (Class/forName n))) before types))
(def t (app.types/->T 1 2)) (p "deref" [@t @(app.types/->T 2 3)])
(binding [*ns* (the-ns 'app.types)]
  (eval '(p/deftype+ T [^long a b] clojure.lang.IDeref (deref [_] (if (> a 1) b "x\\y\"é")))) (p "same form" (instance? (resolve 'T) t))
  (eval '(p/deftype+ T [^long a b] clojure.lang.IDeref (deref [_] :other))) (p "other form" (instance? (resolve 'T) t))
  (eval '(p/defrecord+ R [a ^String b] Object (toString [_] "new"))) (names))
(defn paths [] (sort (for [[s v] (ns-interns 'app.paths) :when (str/starts-with? (str s) "pathcache")] [(bound? v) (some-> (when (bound? v) @v) class .getName) (norm (dissoc (meta v) :name :line :column)) (some? (com.rpl.specter.impl/get-cell @v))])))
E
cat >> "$T/check.clj" <<'E'
(p "paths" (paths)) (p "f" [(app.paths/f [{:a 2} {:a 3}] :a) (app.paths/f [{:b 4}] :b) (app.paths/g {:x [1 2]})]) (p "paths used" (paths))
(p "counter" @@(resolve 'taoensso.encore.signals/callsite-counter))
(p "signal" [(app.signals/s) (app.signals/s)])
(p "ids" (re-seq #"\"[a-z.]+/\d+\"" (norm (macroexpand '(taoensso.telemere/signal! {:level :info :limit [[1 1000]]})))))
(shutdown-agents)
E
bad=0; plain() { sed "s/^20[0-9T:.-]*Z //" "$1" > "$1.p"; }
src() { java -cp "$CP" clojure.main -e "(require 'user)" "$T/check.clj" > "$T/source" 2> "$T/source.err"; grep -q '^ids' "$T/source" || { echo "FAIL the check does not run from source"; grep "Caused\|^Exec\|^Synt" "$T/source.err" | tail -3; exit 1; }; }; src
"$I" build --cache "$T/cache" --cp "$CP" --preload "" > "$T/build" 2>&1 || { echo "FAIL build"; tail -5 "$T/build"; exit 1; }
for n in 1 2 3; do
  [ $n = 1 ] || src
  "$I" start --cache "$T/cache" --cp "$CP" --preload "" -- "$T/check.clj" > "$T/image" 2> "$T/image.err"
  plain "$T/source"; plain "$T/image"; [ -z "$SHOW" ] || cat "$T/image.p"; if cmp -s "$T/source.p" "$T/image.p"; then echo "ok   start $n: state of the libraries as from source ($(wc -l < "$T/source" | tr -d ' ') lines)"; else echo "FAIL start $n"; diff "$T/source.p" "$T/image.p" | cut -c1-400 | head -20; grep -v WARN "$T/image.err" | head -5; bad=1; fi
  grep '^clj-image' "$T/image.err"
  # the second start has one file from source; in the third the types are changed, and code of the image looks them up by name
  if [ $n = 1 ]; then echo ';; again' >> src/app/signals.clj; else sed 's/(> a 1)/(> a 2)/; s/String b\]/String b] Object (toString [_] "edited")/' src/app/types.clj > "$T/x"; mv "$T/x" src/app/types.clj; fi
done
if grep -q 'state while' "$T/build"; then echo "FAIL units that load from source every time: $(grep 'state while' "$T/build")"; bad=1; else echo "ok   no unit has to load from source for its state"; fi
exit $bad
