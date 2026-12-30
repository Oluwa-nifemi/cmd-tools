#!/bin/bash
# img/test/load_threads.sh TOOL: threads that run while a namespace loads and use what it has defined so far, a load that fails, and
# in which order a def sets value and metadata. Same output from the image as from source; before the fix the image waited for ever.
# bash 3.2 + BSD tools. TEST_DIR for the files.
T=${1:-$(cd "$(dirname "$0")/.." && pwd)/bin/clj-image}
case $T in /*) ;; *) T=$PWD/$T ;; esac
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-threads}; rm -rf "$W"; mkdir -p "$W/p/src/acme"; cd "$W/p" || exit 1
M=${M2:-$HOME/.m2/repository}
echo "src:$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar" > cp.txt
cat > src/user.clj <<'EOF'
(ns user (:require [acme.data] [acme.deep] [acme.defs]))
(def failed (try (require 'acme.fails) :loaded
  (catch Exception e [(class e) (dissoc (ex-data e) :clojure.error/line :clojure.error/column) (class (.getCause e)) (.getMessage (.getCause e))])))
(def again (try (require 'acme.fails) :loaded (catch Exception e (class e))))
EOF
cat > src/acme/data.clj <<'EOF'
(ns acme.data)
(defn helper [] :helped)
(def by-thread (let [p (promise)] (.start (Thread. (fn [] (deliver p (helper))))) (deref p)))
(defn inc2 [x] (+ 2 x))
(def by-future @(future (inc2 1)))
(defmacro twice [x] (list 'do x x))
(def by-pmap (doall (pmap (fn [i] (inc2 i)) (range 40))))
(defn late [] by-pmap)
(def joined (let [r (atom nil) t (Thread. (fn [] (reset! r (count (late)))))] (.start t) (.join t) @r))
EOF
cat > src/acme/deep.clj <<'EOF'
(ns acme.deep (:require [acme.data :as d]))
(defn f [x] (d/inc2 x))
(def loaded-by-thread (do @(future (require 'acme.inner)) @(resolve 'acme.inner/v)))
EOF
cat > src/acme/inner.clj <<'EOF'
(ns acme.inner)
(def v ((resolve 'acme.deep/f) 5))
EOF
cat > src/acme/defs.clj <<'EOF'
(ns acme.defs)
(def ^:macro top (fn [_ _] 1))
(when true (def ^:macro in-when (fn [_ _] 2)))
(def order (atom []))
(let [] (def ^{:k (swap! order conj :meta)} o (swap! order conj :init)))
(def ^{:k (swap! order conj :meta)} o2 (swap! order conj :init))
(def outer (def ^:macro inner (fn [_ _] 3)))
(def by-fn ((fn [] (def ^:macro in-fn (fn [_ _] 4)))))
(try (def ^{:k 1} thr (throw (Exception. "boom"))) (catch Exception e nil))
EOF
cat > src/acme/fails.clj <<'EOF'
(ns acme.fails)
(defn ok [] 1)
(when (some #{"-Dacme=fail"} (.getInputArguments (java.lang.management.ManagementFactory/getRuntimeMXBean))) (throw (IllegalStateException. "no")))
(def end (ok))
EOF
cat > probe.clj <<'EOF'
(prn :data acme.data/by-thread acme.data/by-future (reduce + acme.data/by-pmap) acme.data/joined)
(prn :deep acme.deep/loaded-by-thread)
(prn :fails user/failed user/again)
(prn :defs (for [s '[top in-when inner in-fn]] (.isMacro ^clojure.lang.Var (ns-resolve 'acme.defs s))) @acme.defs/order (:k (meta #'acme.defs/thr)))
(when true (def ^:macro at-repl (fn [_ _] 4)))
(def ^:macro at-repl2 (fn [_ _] 4))
(prn :at-repl (.isMacro #'at-repl) (.isMacro #'at-repl2))
(System/exit 0)
EOF
run() { ( perl -e 'alarm shift; exec @ARGV' "$@" ) 2>&1; }      # macOS has no timeout
run 280 "$T" build --cache "$W/cache" --cp-file cp.txt > "$W/build.log" || { echo "FAIL build (code $?)"; tail -5 "$W/build.log"; exit 1; }
fail=0
for o in "" "-Dacme=fail"; do
  JAVA_TOOL_OPTIONS=$o run 60 "$T" start --cache "$W/none" --cp-file cp.txt -- -i probe.clj | grep '^:' > "$W/source"
  CLJ_IMAGE_JVM_OPTS=$o run 60 "$T" start --cache "$W/cache" --cp-file cp.txt -- -i probe.clj > "$W/all"
  grep '^:' "$W/all" > "$W/image"
  [ $(wc -l < "$W/source") = 5 ] && cmp -s "$W/source" "$W/image" && ! grep -q 'from source' "$W/all"
  if [ $? = 0 ]; then echo "ok   threads during the load, failing load ${o:-(none)}"; else echo "FAIL ${o:-(none)}"; diff "$W/source" "$W/image"; tail -5 "$W/all"; fail=1; fi
done
exit $fail
