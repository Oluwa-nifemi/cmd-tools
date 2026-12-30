#!/bin/bash
# img/test/load_failures.sh [TOOL]: (1) the class that a proxy extends has a static initialiser that fails until the program has set a
# property: neither loading the file nor building may run it; (2) a namespace named for preload fails while it loads: the next require
# loads it again, and fails or works as from source. bash 3.2 + BSD tools, javac. TEST_DIR for the files.
T=${1:-$(cd "$(dirname "$0")/.." && pwd)/bin/clj-image}
case $T in /*) ;; *) T=$PWD/$T ;; esac
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
JB=${JAVA_HOME:+$JAVA_HOME/bin/}
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-failures}; rm -rf "$W"; mkdir -p "$W/p/src/acme" "$W/p/classes" "$W/p/java/acme"; cd "$W/p" || exit 1
M=${M2:-$HOME/.m2/repository}
CP="src:classes:$M/org/clojure/clojure/1.12.7/clojure-1.12.7.jar:$M/org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar:$M/org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar"
cat > java/acme/Base.java <<'EOF'
package acme;
public class Base {
  static { if (System.getProperty("acme.ready") == null) throw new IllegalStateException("not ready"); System.out.println("Base initialised"); }
  public String hi() { return "base"; }
}
EOF
cat > java/acme/Loud.java <<'EOF'
package acme;
public interface Loud { Object X = say(); static Object say() { System.out.println("Loud initialised"); return 1; } default int n() { return 7; } }
EOF
"${JB}javac" -d classes java/acme/*.java || exit 1
echo '(ns user (:require acme.prox))' > src/user.clj
cat > src/acme/prox.clj <<'EOF'
(ns acme.prox (:import (acme Base Loud)))
(defn make [] (proxy [Base] [] (hi [] (str "proxy of " (proxy-super hi)))))
(defn loud [] (proxy [Object Loud] [] (toString [] "loud")))
(println "prox loaded")
EOF
cat > src/acme/early.clj <<'EOF'
(ns acme.early (:require [acme.before]))
(def a 1)
(when (and (some #{"-Dacme=fail"} (.getInputArguments (java.lang.management.ManagementFactory/getRuntimeMXBean))) (nil? (System/getProperty "acme.go")))
  (throw (ex-info "not yet" {:a 1})))
(def b 2)
EOF
echo '(ns acme.before) (println "before loaded") (def x 1)' > src/acme/before.clj
echo '(ns acme.uses (:require [acme.early :as e])) (def c [e/a e/b])' > src/acme/uses.clj
fail=0
"$T" build --cache "$W/cache" --cp "$CP" --preload acme.early,acme.uses > "$W/build.log" 2>&1 || { echo "FAIL  build"; tail -5 "$W/build.log"; exit 1; }
if grep -q 'Base initialised' "$W/build.log"; then echo "FAIL  the build initialised Base"; fail=1; fi
one() {      # NAME JVM-OPTION FORM...
  n=$1; o=$2; shift 2; f=(); for x in "$@"; do f=("${f[@]}" -e "$x"); done
  CLJ_IMAGE_JVM_OPTS=$o "$T" start --cache "$W/cache" --cp "$CP" --preload acme.early,acme.uses -- "${f[@]}" > "$W/$n.img" 2> "$W/$n.err"
  # preloading is the tool's own: from source the same requires stand first, their failure is passed over
  "${JB}java" $o -cp "$CP" clojure.main -e "(require 'user)" "${f[@]}" > "$W/$n.src" 2> "$W/$n.src.err"
  grep -v '^before loaded' "$W/$n.img" > "$W/$n.i"; grep -v '^before loaded' "$W/$n.src" > "$W/$n.s"
  if [ -s "$W/$n.s" ] && cmp -s "$W/$n.i" "$W/$n.s" && ! grep -q 'no image\|not used\|from source' "$W/$n.err"; then echo "ok    $n: $(tr '\n' ' ' < "$W/$n.s" | cut -c1-150)"
  else echo "FAIL  $n"; diff "$W/$n.i" "$W/$n.s" | head -8; grep '^clj-image' "$W/$n.err"; fail=1; fi
}
TRY="(defn t [n] (try (require n) [:ok (boolean (find-ns n))] (catch Throwable e [(class e) (when-let [c (.getCause e)] [(class c) (.getMessage c)]) (boolean (find-ns n)) (contains? (loaded-libs) n)])))"
G='(System/setProperty "acme.go" "1")'
one proxy -Dacme=no "(str (.isInstance clojure.lang.IProxy (acme.prox/loud)))" "(try (acme.prox/make) (catch Throwable e (class e)))"
one proxy_ready -Dacme=no '(System/setProperty "acme.ready" "1")' "(.hi (acme.prox/make))"
one first_require -Dacme=fail "$TRY" "(prn (find-ns 'acme.early) (contains? (loaded-libs) 'acme.early) (t 'acme.early))" "(prn (t 'acme.early))"
one dependent -Dacme=fail "$TRY" "(prn (t 'acme.uses))" "(prn (t 'acme.uses))"
one cause_gone -Dacme=fail "$TRY" "$G" "(prn (t 'acme.early))" "(prn (t 'acme.uses))" "@(resolve 'acme.uses/c)"
one gone_later -Dacme=fail "$TRY" "(prn (t 'acme.uses))" "$G" "(require 'acme.early :reload)" "(prn (t 'acme.early) (t 'acme.uses))" "@(resolve 'acme.uses/c)"
exit $fail
