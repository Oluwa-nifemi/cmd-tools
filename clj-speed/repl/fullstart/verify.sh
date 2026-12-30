#!/bin/bash
# Builds from this checkout, generates the small fixture, builds its image and runs the correctness suite. Linux harness.
set -euo pipefail
H=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d /tmp/fsv.XXXX); trap 'rm -rf "$T"' EXIT
"$H/build.sh" "$T/bin"
mkdir -p "$T/p/resources" "$T/lh"
GN=130 GROOT=$T/p GLIBS=$H/fixtures/libs-small.txt python3 "$H/fixtures/gen2.py"
sed 's/:jvm-opts \[\]/:jvm-opts ["-Xmx3g"]/' "$H/fixtures/project-830.clj" > "$T/p/project.clj"
# code that javac-like stack accounting gets wrong easily: primitive arithmetic, an if as a loop-free initialiser, destructuring
cat > "$T/p/src/acme/prim.clj" <<'E'
(ns acme.prim)
(defn g [x] x)
(defn f [{:keys [b]} z] (let [s (if (zero? (rand-int 2)) -1 1)] (g (* s (rand-int (int (* 0.1 b)))))))
(defmacro defpoly [n & cs] (let [x (with-meta (gensym "x") {:tag 'double})] (list 'defn n [x] (reduce (fn [a c] (list '+ (list '* a x) c)) cs))))
(defpoly poly 1.5 -2 3.25)
(defn sum ^long [^long n] (loop [i 0 a 0] (if (< i n) (recur (inc i) (+ a (if (even? i) i (- i)))) a)))
(def checked [(class (f {:b 100} 1)) (poly 2.0) (sum 11)])
(def ^:macro alias-of-when "a macro made by def" #'clojure.core/when)
E
sed 's/^   \[clj-reload.core/   [acme.prim]\n&/' "$T/p/dev/user.clj" > "$T/u"; mv "$T/u" "$T/p/dev/user.clj"; grep -q acme.prim "$T/p/dev/user.clj"
# files that nothing loads: clj-reload reads them all the same
mkdir -p "$T/p/test/acme"; for i in 1 2 3 4 5 6 7 8; do printf '(ns acme.t%s-test\n  (:require [clojure.test :refer [deftest is]] [acme.prim :as p]))\n(deftest t (is (= 1 (p/g 1))))\n' $i > "$T/p/test/acme/t${i}_test.clj"; done
cd "$T/p"; printf '.nrepl-port\ntarget/\n' > .gitignore; git init -q -b main; git add -A; git -c user.name=x -c user.email=x@x commit -qm fixture
export LEIN_HOME=$T/lh LEIN_OFFLINE=1 LEINLAUNCH_CACHE=$T/plans CLJ_IMAGE_CACHE=$T/images LEINLAUNCH_IMAGE_HOME=$T/images LC_CTYPE=C.UTF-8 LEINLAUNCH_NO_BUILD=1
python3 "$H/bench/bench.py" -n 1 -d "$T/p" -- "$T/bin/leinlaunch" repl :headless
"$T/bin/img/bin/clj-image" build "$("$T/bin/leinlaunch" plan repl :headless)"
bash "$H/img/test/reload_parses.sh" | sed "s/^PASS /ok   /; s/^FAIL /FAIL /"
python3 "$H/fullstart/test.py" "$T/bin/leinlaunch" "$T/bin/img/bin/clj-image" "$T/p"
if command -v strace >/dev/null; then env -u LEINLAUNCH_NO_BUILD FASTLEIN_CACHE="$T" FASTLEIN_NO_PREPARE=1 python3 "$H/fullstart/test_launches.py" "$T/bin" "$T/p"; else echo "test_launches.py skipped: no strace"; fi
