#!/bin/bash
# delta_types.sh PATH/TO/clj-image [CASE ...] : types whose class is replaced by a delta image while others that are linked
# to them stay in the whole image (or are loaded from source): deftype, record, definterface, defprotocol, proxy, and files
# with a state-changing macro, which every start loads from source while it keeps the image's types.
# Per case: whole image, edit, rebuild (must give a delta that holds the named class), start, compare with a load from
# source; then another edit of a later file and the same comparison. bash 3.2 + BSD tools; clojure 1.12.7 in ~/.m2.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [CASE ...]" >&2; exit 2; }; shift; ONLY=" $* "
I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/dtypes.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P)
[ -n "$KEEP" ] && echo "work: $T" || trap 'rm -rf "$T"' EXIT
export CLJ_IMAGE_DELTA=1 CLJ_IMAGE_DELTA_MAX=100; fail=0

f() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }
new() { name=$1; mkdir -p "$T/$1/src"; cd "$T/$1" || exit 2; }
wanted() { [ "$ONLY" = "  " ] || case $ONLY in *" $name "*) ;; *) return 1;; esac; }
build() { "$I" build --cache "$T/$name/cache" --cp "src:$JARS" --preload "" > build.log 2>&1 || { echo "FAIL  $name: build ($1)"; grep -m5 'Error\|Exception\|clj-image' build.log | cut -c1-200; fail=1; return 1; }; }
cmp_() {        # STEP FORM
  local img src
  img=$("$I" start --cache "$T/$name/cache" --cp "src:$JARS" --preload "" -- -e "$2" 2> start.err)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "(require 'user)" -e "$2" 2> src.err)
  if [ -z "$src" ]; then echo "FAIL  $name, $1: the case itself fails from source: $(grep -m2 'Exception\|Error' src.err | cut -c1-160)"; fail=1
  elif [ "$img" != "$src" ]; then echo "STALE $name, $1: image '$img' source '$src' $(grep -m3 'Exception\|Error\|clj-image' start.err | cut -c1-160)"; fail=1
  else echo "ok    $name, $1: $src"; fi
}
run() {         # CLASS-IN-DELTA FILE SED-EXPRESSION FORM
  build "whole" || return
  cmp_ "whole image" "$4"
  sed "$3" "$2" > edited && mv edited "$2"
  build "delta" || return
  local d
  d=$(ls "$T/$name"/cache/images/*/gen-*/delta.[bj]?? 2>/dev/null | head -1)
  if [ -z "$d" ]; then echo "FAIL  $name: no delta image was made"; fail=1
  elif ! unzip -Z1 "$d" | grep -q -x -F "$1.class"; then echo "FAIL  $name: the delta does not hold $1"; fail=1; fi
  cmp_ "delta image" "$4"
  echo '(def later 1)' >> src/c.clj
  cmp_ "delta image, then a later file edited" "$4"
}
state() { f src/m.clj '(ns m) (def n (atom 0)) (defmacro id [] (swap! n inc))'; }
user() { f src/user.clj '(ns user (:require c))'; }

new kept_type           # the class of a type that a start keeps, while it loads the file from source, is in the delta
if wanted; then
  user; state
  f src/a.clj '(ns a (:require m)) (def x (m/id)) (defprotocol P (p [_])) (deftype T [g] P (p [_] :v1)) (defrecord R [h] P (p [_] :r1)) (definterface J (j [])) (defn mk [] (->T 1))'
  f src/c.clj '(ns c (:require a) (:import (a T R J))) (def t (a/mk)) (defn f [] [(a/p t) (instance? T t) (instance? T (T. 2)) (.g ^T t) (a/p (a/->R 1)) (instance? R (R. 1)) (instance? a.P t) (instance? (Class/forName "a.T") t) (= (class t) a.T (resolve (quote a.T)))])'
  run 'a/T' src/a.clj 's/:v1/:v2/' '(prn (c/f))'
fi

new iface_in_delta      # an interface changes, the file that implements it does not
if wanted; then
  user
  f src/p.clj '(ns p) (definterface I (f []))'
  f src/q.clj '(ns q (:require p) (:import (p I))) (deftype Q [] I (f [_] :q)) (def q (Q.)) (def re (reify I (f [_] :re))) (def px (proxy [Object p.I] [] (f [] :px)))'
  f src/c.clj '(ns c (:require q) (:import (p I))) (defn call [^I x] (.f x)) (defn f [] [(mapv (juxt (fn [x] (instance? I x)) (fn [x] (instance? (Class/forName "p.I") x)) call) [q/q q/re q/px (q.Q.)]) (count (.getMethods p.I))])'
  run 'p/I' src/p.clj 's/(f \[\])/(f []) (g [])/' '(prn (c/f))'
fi

new protocol_in_delta   # a protocol gains a method; implementers inline, extended and reified are in other files
if wanted; then
  user
  f src/p.clj '(ns p) (defprotocol P (f [_]))'
  f src/q.clj '(ns q (:require p)) (defrecord R [] p/P (f [_] :r)) (deftype U [] p/P (f [_] :u)) (def r (->R)) (def re (reify p/P (f [_] :re))) (extend-protocol p/P String (f [_] :s))'
  f src/c.clj '(ns c (:require p q)) (defn f [] [(mapv (juxt p/f (fn [x] (satisfies? p/P x))) [q/r (q/->U) q/re "x"]) (instance? p.P q/r) (instance? p.P (q.U.)) (instance? (:on-interface p/P) q/re)])'
  run 'p/P' src/p.clj 's/(f \[_\])/(f [_]) (g [_])/' '(prn (c/f))'
fi

new impl_in_delta       # the reverse: only the implementers change, interface and protocol stay in the whole image
if wanted; then
  user
  f src/p.clj '(ns p) (definterface I (f [])) (defprotocol P (g [_]))'
  f src/q.clj '(ns q (:require p) (:import (p I))) (deftype Q [] I (f [_] :v1) p/P (g [_] :v1)) (def q (Q.))'
  f src/c.clj '(ns c (:require p q) (:import (p I))) (defn f [] [(.f ^I q/q) (p/g q/q) (instance? I q/q) (instance? p.P q/q) (satisfies? p/P (q/->Q))])'
  run 'q/Q' src/q.clj 's/:v1/:v2/g' '(prn (c/f))'
fi

new kept_iface          # a file that every start loads from source defines the interface and protocol; implementers elsewhere
if wanted; then
  user; state
  f src/p.clj '(ns p (:require m)) (def x (m/id)) (definterface I (f [])) (defprotocol P (g [_]))'
  f src/q.clj '(ns q (:require p) (:import (p I))) (deftype Q [] I (f [_] :q) p/P (g [_] :g)) (def q (Q.))'
  f src/c.clj '(ns c (:require p q) (:import (p I))) (defn f [] [(.f ^I q/q) (p/g q/q) (instance? I q/q) (instance? p.I (q/->Q)) (instance? p.P q/q) (satisfies? p/P q/q)])'
  run 'p/I' src/p.clj 's/(f \[\])/(f []) (h [])/' '(prn (c/f))'
fi

new kept_impl           # a file that every start loads from source implements them; the type's own class is in the delta
if wanted; then
  user; state
  f src/p.clj '(ns p) (definterface I (f [])) (defprotocol P (g [_]))'
  f src/q.clj '(ns q (:require m p) (:import (p I))) (def x (m/id)) (deftype Q [] I (f [_] :v1) p/P (g [_] :v1)) (def q (Q.))'
  f src/c.clj '(ns c (:require p q) (:import (p I) (q Q))) (defn f [] [(.f ^I q/q) (p/g q/q) (instance? Q q/q) (instance? Q (Q.)) (instance? I q/q) (satisfies? p/P q/q)])'
  run 'q/Q' src/q.clj 's/:v1/:v2/g' '(prn (c/f))'
fi

new load_time_lookup    # a file that names a replaced class only in text: it evaluates and resolves while it loads
if wanted; then
  user
  f src/p.clj '(ns p) (defrecord R [a] Object (toString [_] "v1"))'
  f src/c.clj '(ns c (:require p)) (def k (eval (read-string "p.R"))) (def k2 (resolve (symbol "p.R"))) (def k3 (.loadClass (clojure.lang.RT/baseLoader) "p.R")) (def y (eval (read-string "(p.R. 1)"))) (defn f [] (let [r (p/->R 1)] [(= k (class r)) (= k2 (class r)) (= k3 (class r)) (str y) (= y r)]))'
  run 'p/R' src/p.clj 's/v1/v2/' '(prn (c/f))'
fi

new eval_type           # a type made by eval while a file loads (as potemkin's def-map-type does it), kept and in the delta
if wanted; then
  user; state
  f src/a.clj '(ns a (:require m)) (def x (m/id)) (defprotocol P (p [_])) (eval (quote (deftype E [] P (p [_] :v1))))'
  f src/c.clj '(ns c (:require a)) (def e (eval (quote (a.E.)))) (defn f [] [(a/p e) (instance? (resolve (quote a.E)) e) (instance? a.P e)])'
  run 'a/E' src/a.clj 's/:v1/:v2/' '(prn (c/f))'
fi

exit $fail
