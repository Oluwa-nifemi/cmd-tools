#!/bin/bash
# prefix_cases.sh PATH/TO/img/bin/clj-image [CASE...]
# Invented projects that attack the rule "exact image, or image units up to the first changed unit and source from there on".
# Each case: build an image, edit, start from the image, load the edited project from source, compare.
# Prints "ok" or "STALE" per case (exit status 1 while any is STALE). bash 3.2 + BSD tools, only the clojure jars.
# README.md says for each case what the rule has to record or do for it to pass.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [CASE...]" >&2; exit 2; }
I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I"); shift; ONLY=" $* "
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/prefix.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT; fail=0

want() { [ "$ONLY" = "  " ] || case $ONLY in *" $1 "*) return 0;; *) return 1;; esac; }
new() { N=$1; CP=src:$JARS; mkdir -p "$T/$1/src"; cd "$T/$1" || exit 2; }
JAR=${JAVA_HOME:+$JAVA_HOME/bin/}jar
mkjar() { mkdir -p "$(dirname "$1")"; "$JAR" cf "$1" -C "$2" .; }   # mkjar FILE DIR
w() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }          # w FILE CONTENT
build() { "$I" build --cache "$T/cache-$N" --cp "$CP" --preload "" > build.log 2>&1 || { echo "$N: build failed"; grep -m3 -E 'Exception|Error|NOT COMPILED' build.log; fail=1; return 1; }; }
check() {    # check PROBE : image start and source load of the project as it is now
  local img src
  img=$("$I" start --cache "$T/cache-$N" --cp "$CP" --preload "" -- -e "$1" 2> start.err)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "$CP" clojure.main -e "$1" 2> source.err)
  img=$(echo $img); src=$(echo $src)      # one line
  if [ "$img" = "$src" ] && [ -n "$src" ]; then echo "ok    $N  $src"
  else echo "STALE $N  image: $img  source: $src   $(grep -m1 -o '[0-9]* changed file.*' start.err) $(grep -m1 -E 'not used|no image|from source\$' start.err)"; fail=1; fi
}

# ---------------------------------------------------------------- what "after" has to mean
if want nested_child; then new nested_child   # x changes above its (require y): y ENDS before x ends, yet must not come from the image
w src/user.clj '(ns user (:require x))'
w src/r.clj '(ns r) (def flag (atom nil)) (defmacro known [] (deref flag))'
w src/x.clj '(ns x (:require r)) (reset! r/flag :old) (require (quote y))'
w src/y.clj '(ns y (:require r)) (defn v [] (r/known))'
build && { w src/x.clj '(ns x (:require r)) (reset! r/flag :new) (require (quote y))'; check '(prn (y/v))'; }
fi
if want enclosing; then new enclosing         # a requires b, b changes: a started first, but its later forms saw b
w src/user.clj '(ns user (:require a))'
w src/r.clj '(ns r) (def reg (atom [])) (defmacro known [] (deref reg))'
w src/b.clj '(ns b (:require r)) (swap! r/reg conj :old)'
w src/a.clj '(ns a (:require r b)) (defn v [] (r/known))'
build && { w src/b.clj '(ns b (:require r)) (swap! r/reg conj :new)'; check '(prn (a/v))'; }
fi
if want user_tail; then new user_tail         # user.clj encloses everything
w src/r.clj '(ns r) (def reg (atom [])) (defmacro known [] (deref reg))'
w src/b.clj '(ns b (:require r)) (swap! r/reg conj :old)'
w src/user.clj "(require 'r 'b)
(def v (r/known))"
build && { w src/b.clj '(ns b (:require r)) (swap! r/reg conj :new)'; check '(prn user/v)'; }
fi
if want thread_load; then new thread_load     # a unit loaded by another thread while the changed unit is loading
w src/user.clj '(ns user (:require a b))'
w src/r.clj '(ns r) (def flag (atom nil)) (def go (promise)) (def done (promise)) (defmacro known [] (deref flag))'
w src/a.clj '(ns a (:require r)) (future (deref r/go) (try (require (quote c)) (finally (deliver r/done true))))'
w src/b.clj '(ns b (:require r)) (reset! r/flag :old) (deliver r/go true) (deref r/done)'
w src/c.clj '(ns c (:require r)) (defn v [] (r/known))'
build && { w src/b.clj '(ns b (:require r)) (reset! r/flag :new) (deliver r/go true) (deref r/done)'; check '(do (prn (c/v)) (shutdown-agents))'; }
fi

# ---------------------------------------------------------------- the image's prefix is compiled code: is its state that of source?
if want expansion_effect; then new expansion_effect   # a macro registers while expanding; a compiled unit does not expand
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (atom [])) (defmacro register [k] (swap! reg conj k) nil) (defmacro known [] (deref reg))'
w src/a.clj '(ns a (:require m)) (m/register :a)'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/known)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/known)])'; check '(prn (b/v))'; }
fi
if want expansion_effect_rebuild; then new expansion_effect_rebuild   # the same, but the image is EXACT: built on top of cached units
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (atom [])) (defmacro register [k] (swap! reg conj k) nil) (defmacro known [] (deref reg))'
w src/a.clj '(ns a (:require m)) (m/register :a)'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/known)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/known)])'; build && check '(prn (b/v))'; }
fi
if want expansion_intern; then new expansion_intern   # a macro defines a helper var while expanding (specter, potemkin)
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (defmacro helper [] (intern (quote m) (quote made) 42) nil) (defmacro has [] (boolean (some-> (resolve (quote m/made)) deref)))'
w src/a.clj '(ns a (:require m)) (m/helper)'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/has)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/has)])'; check '(prn (b/v))'; }
fi
if want reload_while_loading; then new reload_while_loading   # a unit reloads another while loading (test namespaces do)
w src/user.clj '(ns user (:require d e))'
w src/r.clj '(ns r) (defonce n (atom 0))'
w src/d.clj '(ns d (:require r)) (swap! r/n inc)'
w src/e.clj "(ns e (:require r)) (require 'd :reload) (def seen (deref r/n))"
build && check '(prn e/seen)'                # no edit at all
fi

# ---------------------------------------------------------------- classes of units the image must not use
if want stale_class; then new stale_class     # a finds a record of b by name; b changed: the app loader still has the old class
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (defn fields [] (count (.getDeclaredFields (Class/forName "b.R"))))'
w src/b.clj '(ns b) (defrecord R [x])'
build && { w src/b.clj '(ns b) (defrecord R [x y z])'; check '(prn (try (a/fields) (catch Exception e (class e))))'; }
fi
if want class_probe; then new class_probe     # no edit: a looks for a class of a unit that is not loaded yet
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (def seen (try (Class/forName "b.R") true (catch ClassNotFoundException _ false)))'
w src/b.clj '(ns b) (defrecord R [x])'
build && check '(prn a/seen)'
fi

# ---------------------------------------------------------------- inputs that are not looked up on the class path
if want file_read; then new file_read         # a macro slurps a file by path
w src/user.clj '(ns user (:require b))'; w conf.txt old
w src/b.clj '(ns b) (defmacro conf [] (slurp "conf.txt")) (defn v [] (conf))'
build && { w conf.txt new; check '(prn (b/v))'; }
fi
if want load_file; then new load_file         # (load-file) brings in a macro that a later unit expands
w src/user.clj '(ns user (:require a b))'
w gen/macros.clj '(ns gm) (defmacro k [] :old)'
w src/a.clj '(ns a) (load-file "gen/macros.clj")'
w src/b.clj '(ns b) (defn v [] (gm/k))'
build && { w gen/macros.clj '(ns gm) (defmacro k [] :new)'; check '(prn (b/v))'; }
fi
if want env_var; then new env_var             # a macro reads the environment; the start has another one
w src/user.clj '(ns user (:require b))'
w src/b.clj '(ns b) (defmacro mode [] (str (System/getenv "PREFIX_CASE_MODE"))) (defn v [] (mode))'
export PREFIX_CASE_MODE=old; build && { export PREFIX_CASE_MODE=new; check '(prn (b/v))'; }
unset PREFIX_CASE_MODE
fi
if want listed_dir; then new listed_dir       # plugins are found with java.io; a new one appears
w src/user.clj '(ns user (:require loader b))'
w src/r.clj '(ns r) (def reg (atom [])) (defmacro known [] (vec (sort (deref reg))))'
w src/plugins/p1.clj '(ns plugins.p1 (:require r)) (swap! r/reg conj :p1)'
w src/loader.clj '(ns loader) (doseq [f (sort (.list (java.io.File. "src/plugins")))] (require (symbol (str "plugins." (subs f 0 (- (count f) 4))))))'
w src/b.clj '(ns b (:require r)) (defn v [] (r/known))'
build && { w src/plugins/p2.clj '(ns plugins.p2 (:require r)) (swap! r/reg conj :p2)'; check '(prn (b/v))'; }
fi
if want listed_resource_dir; then new listed_resource_dir   # the directory is found as a resource, a later unit reads the result
w src/user.clj '(ns user (:require a b))'
w src/items/one.edn '1'
w src/a.clj '(ns a (:require [clojure.java.io :as io])) (def names (vec (sort (.list (io/file (io/resource "items"))))))'
w src/b.clj '(ns b (:require a)) (defmacro n [] (count a/names)) (defn v [] (n))'
build && { w src/items/two.edn '2'; check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- lookups that change their answer (expected to pass)
if want cljc_shadowed; then new cljc_shadowed # a .clj appears beside a .cljc and wins
w src/user.clj '(ns user (:require b))'; w src/m.cljc '(ns m) (defmacro k [] :cljc)'
w src/b.clj '(ns b (:require m)) (defn v [] (m/k))'
build && { w src/m.clj '(ns m) (defmacro k [] :clj)'; check '(prn (b/v))'; }
fi
if want resource_appears; then new resource_appears
w src/user.clj '(ns user (:require b))'
w src/b.clj '(ns b (:require [clojure.java.io :as io])) (defmacro opt [] (if-let [u (io/resource "opt.edn")] (slurp u) "none")) (defn v [] (opt))'
build && { w src/opt.edn 'there'; check '(prn (b/v))'; }
fi
if want file_deleted; then new file_deleted   # an optional namespace is removed
w src/user.clj '(ns user (:require b))'; w src/opt.clj '(ns opt) (def x :opt)'
w src/b.clj '(ns b) (defmacro has [] (try (require (quote opt)) true (catch java.io.FileNotFoundException _ false))) (defn v [] (has))'
build && { rm src/opt.clj; check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- lazily built parts of the prefix
if want lazy_after_suffix; then new lazy_after_suffix   # a's fns are built late; b (changed) has replaced a var they use
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (defn x [] 1) (defn f [] (x))'
w src/b.clj '(ns b (:require a)) :old'
build && { w src/b.clj "(ns b (:require a)) (ns-unmap 'a 'x) (intern 'a 'x (fn [] 2))"; check '(prn (a/f) (a/x))'; }
fi

# ---------------------------------------------------------------- the four cases of try-stale-cases-1
if want memo_resource; then new memo_resource
w src/r.txt old; w src/user.clj '(ns user (:require b c))'
w src/m.clj '(ns m (:require [clojure.java.io :as io])) (def read-it (memoize (fn [n] (slurp (io/resource n))))) (defmacro value [] (read-it "r.txt"))'
w src/b.clj '(ns b (:require m)) (defn v [] (m/value))'; w src/c.clj '(ns c (:require m)) (defn v [] (m/value))'
build && { w src/r.txt new; check '(prn [(b/v) (c/v)])'; }
fi
if want registry; then new registry
w src/user.clj '(ns user (:require d b))'; w src/r.clj '(ns r) (def reg (atom #{})) (defmacro known [] (vec (sort (deref reg))))'
w src/d.clj '(ns d (:require r)) (swap! r/reg conj :old)'; w src/b.clj '(ns b (:require r)) (defn v [] (r/known))'
build && { w src/d.clj '(ns d (:require r)) (swap! r/reg conj :new)'; check '(prn (b/v))'; }
fi
if want hidden_refer; then new hidden_refer
w src/user.clj '(ns user (:require b))'; w src/a.clj '(ns a) (defn one [] 1)'
w src/m.clj "(ns m) (defmacro all-of [n] (list 'clojure.core/refer (list 'quote n)))"
w src/b.clj "(ns b (:require m a)) (m/all-of a) (defmacro has [] (boolean (ns-resolve 'b 'two))) (defn v [] (has))"
build && { echo '(defn two [] 2)' >> src/a.clj; check '(prn (b/v))'; }
fi
if want count_refers; then new count_refers
w src/user.clj '(ns user (:require b))'; w src/a.clj '(ns a) (defn one [] 1)'
w src/b.clj '(ns b (:use a)) (defmacro n [] (count (filter (fn [v] (= "a" (str (:ns (meta v))))) (vals (ns-refers (quote b)))))) (defn v [] (n))'
build && { echo '(defn two [] 2)' >> src/a.clj; check '(prn (b/v))'; }
fi
# ---------------------------------------------------------------- classes across the cut, or across a unit that is loaded from source
if want reload_types; then new reload_types   # e reloads d's type and protocol; b, loaded later, uses them (no edit)
w src/user.clj '(ns user (:require d e b))'
w src/d.clj '(ns d) (defprotocol P (p [_])) (deftype T []) (defn mk [] (T.))'
w src/e.clj "(ns e) (require 'd :reload)"
w src/b.clj '(ns b (:require d) (:import d.T)) (defrecord S [] d/P (p [_] :s)) (defn v [] [(instance? T (d/mk)) (instance? (:on-interface d/P) (S.))])'
build && check '(prn (b/v))'
fi
# The next two have expansion writes: "that unit always loads from source" must still pass them.
if want source_unit_types; then new source_unit_types   # the types of the unit that writes while expanding
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (atom [])) (defmacro register [k] (swap! reg conj k) nil)'
w src/a.clj '(ns a (:require m)) (m/register :a) (defprotocol P (p [_])) (deftype T []) (defrecord R [x]) (defn mk [] (T.))'
w src/b.clj '(ns b (:require a) (:import (a T R))) (defrecord S [] a/P (p [_] :s)) (defn v [] [(instance? T (a/mk)) (instance? R (a/->R 1)) (a/p (S.))])'
build && check '(prn (b/v))'
fi
if want gensym_type; then new gensym_type     # a type whose name differs in every process (no edit)
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (atom [])) (defmacro anon [] (let [g (gensym "G")] (swap! reg conj g) (list (quote do) (list (quote deftype) g []) (list (quote def) (quote cls) g) (list (quote defn) (quote mk) [] (list (quote new) g)))))'
w src/a.clj '(ns a (:require m)) (m/anon)'
w src/b.clj '(ns b (:require a)) (defmacro is-it [x] (list (quote instance?) (symbol (.getName ^Class a/cls)) x)) (defn v [] (is-it (a/mk)))'
build && check '(prn (b/v))'
fi

# ---------------------------------------------------------------- writes at compile time that Trace does not record
if want java_write; then new java_write       # a Java collection, not a Clojure reference type
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (java.util.concurrent.ConcurrentHashMap.)) (defmacro register [k] (.put reg k true) nil) (defmacro known [] (vec (sort (keys reg))))'
w src/a.clj '(ns a (:require m)) (m/register :a)'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/known)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/known)])'; check '(prn (b/v))'; }
fi
if want inline_write; then new inline_write   # an :inline fn runs in the compiler, outside macroexpansion
w src/user.clj '(ns user (:require a b))'
w src/m.clj '(ns m) (def reg (atom [])) (defn register {:inline (fn [k] (swap! reg conj k) nil)} [k] nil) (defmacro known [] (deref reg))'
w src/a.clj '(ns a (:require m)) (defn f [] (m/register :a))'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/known)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/known)])'; check '(prn (b/v))'; }
fi
if want reader_write; then new reader_write   # a data reader runs in the reader
w src/user.clj '(ns user (:require a b))'
w src/data_readers.clj '{my/reg m/reg-reader}'
w src/m.clj '(ns m) (def reg (atom [])) (defn reg-reader [k] (swap! reg conj k) k) (defmacro known [] (deref reg))'
w src/a.clj '(ns a (:require m)) #my/reg :a'
w src/b.clj '(ns b (:require m)) (defn v [] [:old (m/known)])'
build && { w src/b.clj '(ns b (:require m)) (defn v [] [:new (m/known)])'; check '(prn (b/v))'; }
fi
# ---------------------------------------------------------------- data readers
if want readers_changed; then new readers_changed     # the project's data_readers.clj names another fn
w src/user.clj '(ns user (:require m b))'
w src/m.clj '(ns m) (defn one [x] [:one x]) (defn two [x] [:two x])'
w src/data_readers.clj '{my/tag m/one}'
w src/b.clj '(ns b) (defn v [] (quote #my/tag 1))'
build && { w src/data_readers.clj '{my/tag m/two}'; check '(prn (b/v))'; }
fi
if want readers_added; then new readers_added         # data_readers.cljc appears in a second project dir; a unit asks which tags there are
CP=src:extra:$JARS; mkdir extra
w src/user.clj '(ns user (:require b))'
w src/b.clj "(ns b) (defmacro tags [] (list (quote quote) (vec (sort (filter (fn [s] (= \"my\" (namespace s))) (keys *data-readers*)))))) (defn v [] (tags))"
build && { w extra/data_readers.cljc '{my/tag clojure.core/identity}'; check '(prn (b/v))'; }
fi
if want readers_jar; then new readers_jar             # a jar's data_readers.clj changes with the jar
CP=src:lib.jar:$JARS
w lib/lr.clj '(ns lr) (defn one [x] [:one x]) (defn two [x] [:two x])'
w lib/data_readers.clj '{my/tag lr/one}'; mkjar lib.jar lib
w src/user.clj '(ns user (:require lr b))'
w src/b.clj '(ns b) (defn v [] (quote #my/tag 1))'
build && { w lib/data_readers.clj '{my/tag lr/two}'; mkjar lib.jar lib; check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- more shadowing
if want jar_shadowed; then new jar_shadowed           # a project file appears that shadows a library namespace
CP=src:lib.jar:$JARS
w lib/x.clj '(ns x) (defmacro k [] :jar)'; mkjar lib.jar lib
w src/user.clj '(ns user (:require b))'
w src/b.clj '(ns b (:require x)) (defn v [] (x/k))'
build && { w src/x.clj '(ns x) (defmacro k [] :project)'; check '(prn (b/v))'; }
fi
if want dir_shadowed; then new dir_shadowed           # the same between two project dirs
CP=src:src2:$JARS
w src2/x.clj '(ns x) (defmacro k [] :second)'
w src/user.clj '(ns user (:require b))'
w src/b.clj '(ns b (:require x)) (defn v [] (x/k))'
build && { w src/x.clj '(ns x) (defmacro k [] :first)'; check '(prn (b/v))'; }
fi
if want class_appears; then new class_appears         # stock AOT output, newer than the source, appears in target/classes
CP=src:target/classes:$JARS; mkdir -p target/classes other
w src/user.clj '(ns user (:require b))'
w src/x.clj '(ns x) (defmacro k [] :source)'
w src/b.clj '(ns b (:require x)) (defn v [] (x/k))'
touch -t 202001010000 src/x.clj
build && { w other/x.clj '(ns x) (defmacro k [] :class)'
  "${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "other:target/classes:$JARS" -Dclojure.compile.path=target/classes clojure.lang.Compile x > /dev/null 2>&1
  check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- a unit from source after the cut changes things of the prefix
if want suffix_extends; then new suffix_extends
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (defprotocol P (p [_])) (definterface I (i [])) (defmulti m identity) (defmethod m :default [_] :none) (defn x [] 1)
(defn call [o] (try (p o) (catch IllegalArgumentException _ :no-impl))) (defn cx [] (x)) (def px (proxy [java.util.AbstractList] [] (size [] 0) (get [_] nil)))'
w src/b.clj '(ns b (:require a)) :old'
build && { w src/b.clj '(ns b (:require a))
(extend-protocol a/P String (p [_] :string))
(deftype T [] a/P (p [_] :type) a.I (i [_] :i))
(defrecord R [])
(extend R a/P {:p (fn [_] :extended)})
(defmethod a/m :b [_] :b)
(alter-var-root (var a/x) (constantly (fn [] 2)))
(def q (proxy [java.util.AbstractList] [] (size [] 3) (get [i] i)))
(defn v [] [(a/call "s") (a/call (T.)) (a/call (R.)) (a/call (reify a/P (p [_] :reified))) (.i ^a.I (T.)) (a/m :b) (a/cx) (count q) (count a/px)])'
  check '(prn (b/v))'; }
fi
if want suffix_spec; then new suffix_spec             # a spec defined after the cut, checked on a prefix fn
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a (:require [clojure.spec.alpha :as s])) (defn f [x] x) (s/fdef f :args (s/cat :x :k/x)) (defn ok? [x] (s/valid? :k/x x))'
w src/b.clj '(ns b (:require [clojure.spec.alpha :as s])) (s/def :k/x int?)'
build && { w src/b.clj '(ns b (:require [clojure.spec.alpha :as s] [clojure.spec.test.alpha :as st] a)) (s/def :k/x string?) (st/instrument (quote a/f))
(defn v [] [(a/ok? "s") (a/f "s") (try (a/f 1) (catch Exception _ :rejected))])'; check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- lazy parts of the prefix, first forced after the suffix
if want lazy_values; then new lazy_values             # delay, lazy-seq, fn bodies, memoize: forced after b changed what they use
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (defn x [] 1) (def d (delay (x))) (def s (lazy-seq (list (x)))) (def mz (memoize (fn [] (x)))) (defn f [] (let [g (fn [] (x))] (g)))'
w src/b.clj '(ns b (:require a)) :old'
build && { w src/b.clj '(ns b (:require a)) (alter-var-root (var a/x) (constantly (fn [] 2))) (defn v [] [(deref a/d) (first a/s) (a/mz) (a/f)])'; check '(prn (b/v))'; }
fi
if want lazy_class; then new lazy_class               # b redefines a record of a; a fn body of a, built later, must keep the first class
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (defrecord R []) (def first-class R) (defn mk [] (R.)) (def d (delay (R.)))'
w src/b.clj '(ns b (:require a)) :old'
build && { w src/b.clj '(ns b (:require a)) (in-ns (quote a)) (defrecord R []) (in-ns (quote b))
(defn v [] [(identical? a/first-class (class (a/mk))) (identical? a/first-class (class (deref a/d)))])'; check '(prn (b/v))'; }
fi

# ---------------------------------------------------------------- two threads
if want thread_binding; then new thread_binding       # a binding of the changed unit is conveyed to a unit loaded by another thread
w src/user.clj '(ns user (:require a))'
w src/r.clj '(ns r) (def ^:dynamic *mode* :none) (defmacro mode [] *mode*)'
w src/a.clj '(ns a (:require r)) (binding [r/*mode* :old] (deref (future (require (quote c)))))'
w src/c.clj '(ns c (:require r)) (defn v [] (r/mode))'
build && { w src/a.clj '(ns a (:require r)) (binding [r/*mode* :new] (deref (future (require (quote c)))))'; check '(do (prn (c/v)) (shutdown-agents))'; }
fi
if want thread_parallel; then new thread_parallel     # two threads load at once; the unit of the slower one changes what a later unit sees
w src/user.clj '(ns user (:require a z))'
w src/r.clj '(ns r) (def reg (atom #{})) (def go (promise)) (defmacro known [] (vec (sort (deref reg))))'
w src/a.clj '(ns a (:require r)) (def f1 (future (require (quote p)))) (def f2 (future (require (quote q)))) (deref f1) (deref f2)'
w src/p.clj '(ns p (:require r)) (deref r/go 5000 nil) (swap! r/reg conj :old)'
w src/q.clj '(ns q (:require r)) (deliver r/go true)'
w src/z.clj '(ns z (:require r)) (defn v [] (r/known))'
build && { w src/p.clj '(ns p (:require r)) (deref r/go 5000 nil) (swap! r/reg conj :new)'; check '(do (prn (z/v)) (shutdown-agents))'; }
fi
# ---------------------------------------------------------------- inputs that did not exist at build time
if want user_added; then new user_added               # user.clj appears; it changes what a preloaded unit's macro saw
w src/r.clj '(ns r) (def reg (atom [])) (defmacro known [] (deref reg))'
w src/b.clj '(ns b (:require r)) (defn v [] (r/known))'
"$I" build --cache "$T/cache-$N" --cp "$CP" --preload b > build.log 2>&1 || { echo "$N: build failed"; fail=1; }
w src/user.clj "(require 'r) (swap! r/reg conj :user)"
img=$("$I" start --cache "$T/cache-$N" --cp "$CP" --preload b -- -e "(prn (b/v))" 2> start.err)
src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "$CP" clojure.main -e "(require 'b) (prn (b/v))" 2> source.err)
if [ "$img" = "$src" ]; then echo "ok    $N  $src"; else echo "STALE $N  image: $img  source: $src"; fail=1; fi
fi
if want probed_class_added; then new probed_class_added   # a macro asks for a Java class that is compiled into target/classes later
CP=src:target/classes:$JARS; mkdir -p target/classes java/x
w src/user.clj '(ns user (:require b))'
w src/b.clj '(ns b) (defmacro has [] (try (Class/forName "x.Y") true (catch ClassNotFoundException _ false))) (defn v [] (has))'
build && { w java/x/Y.java 'package x; public class Y {}'; "${JAVA_HOME:+$JAVA_HOME/bin/}javac" -d target/classes java/x/Y.java; check '(prn (b/v))'; }
fi
# ---------------------------------------------------------------- values of the whole environment that travel through what nobody reports
if want env_delay; then new env_delay         # realised by one form, taken out by the next, read by a macro of another file
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (def d (delay (into {} (System/getenv)))) (deref d) (def y (get (deref d) "PFOO"))'
w src/b.clj '(ns b (:require a)) (defmacro k [] a/y) (defn v [] (k))'
export PFOO=old; build && { export PFOO=new; check '(prn (b/v))'; }; unset PFOO
fi
if want env_javamap; then new env_javamap     # the same through a java.util map filled by interop
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (def m (java.util.HashMap.)) (.putAll m (System/getenv)) (def y (.get m "PFOO"))'
w src/b.clj '(ns b (:require a)) (defmacro k [] a/y) (defn v [] (k))'
export PFOO=old; build && { export PFOO=new; check '(prn (b/v))'; }; unset PFOO
fi
if want env_promise; then new env_promise     # through a local closed over by a fn of the project
w src/user.clj '(ns user (:require a b))'
w src/a.clj '(ns a) (def get-env (let [e (into {} (System/getenv))] (fn [k] (get e k))))  (def y (get-env "PFOO"))'
w src/b.clj '(ns b (:require a)) (defmacro k [] a/y) (defn v [] (k))'
export PFOO=old; build && { export PFOO=new; check '(prn (b/v))'; }; unset PFOO
fi
exit $fail
