#!/bin/bash
# prefix_cases.sh PATH/TO/img/bin/clj-image [CASE...]
# Invented projects that attack the rule "exact image, or image units up to the first changed unit and source from there on".
# Each case: build an image, edit, start from the image, load the edited project from source, compare.
# Prints "ok" or "STALE" per case (exit status 1 while any is STALE). bash 3.2 + BSD tools, only the clojure jars.
# README.md says for each case what the rule has to record or do for it to pass.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [CASE...]" >&2; exit 2; }; I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I"); shift; ONLY=" $* "
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/prefix.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); trap 'rm -rf "$T"' EXIT; fail=0

want() { [ "$ONLY" = "  " ] || case $ONLY in *" $1 "*) return 0;; *) return 1;; esac; }
new() { N=$1; mkdir -p "$T/$1/src"; cd "$T/$1" || exit 2; }
w() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }          # w FILE CONTENT
build() { "$I" build --cache "$T/cache-$N" --cp "src:$JARS" --preload "" > build.log 2>&1 || { echo "$N: build failed"; grep -m3 -E 'Exception|Error|NOT COMPILED' build.log; fail=1; return 1; }; }
check() {    # check PROBE : image start and source load of the project as it is now
  local img src
  img=$("$I" start --cache "$T/cache-$N" --cp "src:$JARS" --preload "" -- -e "$1" 2> start.err)
  src=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -cp "src:$JARS" clojure.main -e "$1" 2> source.err)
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
exit $fail
