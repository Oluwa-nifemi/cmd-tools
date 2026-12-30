#!/bin/bash
# img/test/types_at_once.sh [TOOL]: a record, type and protocol of the image defined again as the very first thing after a start, while fns
# of the image are still pending. Same answers as from source. bash 3.2 + BSD tools. TEST_DIR for the files.
T=${1:-$(cd "$(dirname "$0")/.." && pwd)/bin/clj-image}
case $T in /*) ;; *) T=$PWD/$T ;; esac
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-types}; rm -rf "$W"; mkdir -p "$W/p/src"; cd "$W/p" || exit 1
M=${M2:-$HOME/.m2/repository}
CP="src:$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar"
echo '(ns user (:require a b))' > src/user.clj
cat > src/a.clj <<'EOF'
(ns a)
(defrecord R [x]) (deftype D [x]) (defprotocol P (m [_]))
(defn rec [] R) (defn typ [] D) (defn proto [] P)
(defn ^{:of R} tagged [] 1)
EOF
echo '(ns b (:require a) (:import (a R D))) (defn rec [] R) (defn typ [] D) (defn all [] [R D a/P])' > src/b.clj
fail=0
"$T" build --cache "$W/cache" --cp "$CP" --preload "" > "$W/build.log" 2>&1 || { tail -5 "$W/build.log"; exit 1; }
one() {   # NAME FORM...
  n=$1; shift; a=("$@")
  P='(println (identical? (a/rec) (ns-resolve (quote a) (quote R))) (identical? (a/typ) (ns-resolve (quote a) (quote D))) (identical? (a/rec) (b/rec)) (identical? (a/typ) (b/typ)) (identical? (a/rec) (:of (meta (var a/tagged)))) (= (first (b/all)) (a/rec)))'
  f=(); for x in "${a[@]}"; do f=("${f[@]}" -e "$x"); done
  img=$("$T" start --cache "$W/cache" --cp "$CP" --preload "" -- "${f[@]}" -e "(in-ns 'user)" -e "$P" 2> "$W/$n.err" | tail -1)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "$CP" clojure.main -e "(require 'user)" "${f[@]}" -e "(in-ns 'user)" -e "$P" 2> "$W/$n.src.err" | tail -1)
  if [ -n "$src" ] && [ "$img" = "$src" ]; then echo "ok    $n: $src"; else echo "FAIL  $n: image $img, source $src"; head -3 "$W/$n.err"; fail=1; fi
}
one record "(in-ns 'a)" '(defrecord R [x y])'
one type "(in-ns 'a)" '(deftype D [x y])'
one protocol "(in-ns 'a)" '(defprotocol P (m [_]) (n [_]))'
one in_one_form "(do (in-ns 'a) (eval '(defrecord R [x y])) (eval '(deftype D [x y])))"
one binding "(binding [*ns* (the-ns 'a)] (eval '(defrecord R [x y])))"
one other_ns "(ns c)" '(defrecord R [x y])'
exit $fail
