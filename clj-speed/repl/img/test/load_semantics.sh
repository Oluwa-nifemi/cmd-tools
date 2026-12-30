#!/bin/bash
# load_semantics.sh: a small project whose files notice how they were loaded; the image must answer as a load from source
# does. Covers: *data-readers* can be set!, aliases/imports/refers that a macro made while expanding, names from gensym
# at run time never repeating one that is compiled in, and thread stack size. Needs java 27 and ~/.m2 (or CLJ_JARS).
set -e
H=$(cd "$(dirname "$0")/.." && pwd); W=$(mktemp -d "${TMPDIR:-/tmp}/load-sem.XXXXXX"); trap 'rm -rf "$W"' EXIT
M=${M2:-$HOME/.m2/repository}/org/clojure
CLJ_JARS=${CLJ_JARS:-$M/clojure/1.12.7/clojure-1.12.7.jar:$(ls $M/spec.alpha/*/*.jar | tail -1):$(ls $M/core.specs.alpha/*/*.jar | tail -1)}
mkdir -p "$W/p/src/acme"; cd "$W/p"; echo "src:$CLJ_JARS" > cp.txt
cat > src/user.clj <<'E'
(ns user (:require [acme.core]))
E
cat > src/acme/macros.clj <<'E'
(ns acme.macros)
(defmacro compile-if [test then else] (if (eval test) then else))
(defmacro baked-key [] (keyword (str (gensym "K")) "v"))
E
cat > src/acme/core.clj <<'E'
(ns acme.core (:require [acme.macros :refer [compile-if baked-key]]))
(def set-readers
  (try (set! *data-readers* (assoc *data-readers* 'acme/x identity)) :ok (catch Exception e (.getMessage e))))
(def a (compile-if (do (require '[clojure.zip :as zz]) true) :yes :no))
(def b (compile-if (do (import 'java.util.zip.CRC32) true) :yes :no))
(def c (compile-if (do (require '[clojure.walk :refer [postwalk]]) true) :yes :no))
(def mappings [(str (get (ns-aliases *ns*) 'zz)) (str (get (ns-imports *ns*) 'CRC32)) (str (get (ns-refers *ns*) 'postwalk))])
(def baked (baked-key))
(def baked-number (Long/parseLong (subs (namespace baked) 1)))
(def later-number (Long/parseLong (subs (str (gensym "K")) 1)))
E
cat > probe.clj <<'E'
(println "readers" acme.core/set-readers)
(println "mappings" acme.core/mappings)
(println "gensym-fresh" (> acme.core/later-number acme.core/baked-number))
;; the option itself: whether a given depth overflows depends on when the JIT compiles the function, from source too
(println "stack-size" (.getValue (.getVMOption (java.lang.management.ManagementFactory/getPlatformMXBean com.sun.management.HotSpotDiagnosticMXBean) "ThreadStackSize")))
E
"$H/bin/clj-image" build --cache "$W/cache" --cp-file cp.txt > build.log 2>&1 || { tail -20 build.log; exit 1; }
"$H/bin/clj-image" start --cache "$W/none" --cp-file cp.txt -- -i probe.clj > source.out 2>/dev/null
"$H/bin/clj-image" start --cache "$W/cache" --cp-file cp.txt -- -i probe.clj > image.out 2>image.err
if grep -q '^clj-image:' image.err; then cat image.err; echo "load_semantics: FAILED (image not used as built)"; exit 1; fi
if cmp -s source.out image.out; then cat image.out; echo "load_semantics: ok"
else diff source.out image.out || true; echo "load_semantics: DIFFERS"; exit 1; fi
