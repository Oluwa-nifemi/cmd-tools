#!/bin/bash
# Edits that the soft-edit rules (java/img/Soft.java) have to get right, each in a tiny project: image start on the edited
# project against a source load. Exit status 0 if all agree.   H, W as needed.
T=$(cd "$(dirname "$0")" && pwd); H=${H:-$(dirname "$T")}; W=${W:-${TMPDIR:-/tmp}/img-soft-adv}
if [ -f /workspace/tools/env.sh ]; then . /workspace/tools/env.sh; fi
rm -rf "$W"; mkdir -p "$W"; . "$T/tiny.sh"
"$H/build.sh" "$CLJ_JARS" "$W/_tool" > /dev/null 2>&1 || { echo "tool build failed"; exit 1; }
prep() { mkdir -p "$W/$1/out"; cp "$W/_tool/img.jar" "$W/$1/out/"; }

# a new fn must show up in what the file collected from its own namespace and a macro elsewhere compiled in
c=self_enum; prep $c
file $c src/user.clj <<'E'
(ns user (:require a b))
E
file $c src/a.clj <<'E'
(ns a)
(defn h-one [] 1)
(def handlers (vec (sort (filter #(.startsWith ^String % "h-") (map name (keys (ns-interns 'a)))))))
E
file $c src/m.clj <<'E'
(ns m (:require a))
(defmacro all [] a/handlers)
E
file $c src/b.clj <<'E'
(ns b (:require [m :refer [all]]))
(defn f [] (all))
E
file $c v2/a.clj <<'E'
(ns a)
(defn h-one [] 1)
(defn h-two [] 2)
(def handlers (vec (sort (filter #(.startsWith ^String % "h-") (map name (keys (ns-interns 'a)))))))
E
tiny_case $c "(prn (b/f))"

# the same, the dependent collects the names at load time and another macro compiles them in
c=dep_enum; prep $c
file $c src/user.clj <<'E'
(ns user (:require c))
E
file $c src/a.clj <<'E'
(ns a)
(defn h-one [] 1)
E
file $c src/b.clj <<'E'
(ns b (:require a))
(def names (vec (sort (map name (keys (ns-publics 'a))))))
E
file $c src/c.clj <<'E'
(ns c (:require b))
(defmacro all [] b/names)
(def seen (all))
E
file $c v2/a.clj <<'E'
(ns a)
(defn h-one [] 1)
(defn h-two [] 2)
E
tiny_case $c "(prn c/seen)"

# a "new" defn that replaces a var the old file made through defrecord
c=factory; prep $c
file $c src/user.clj <<'E'
(ns user (:require b))
E
file $c src/a.clj <<'E'
(ns a)
(defrecord R [x])
E
file $c src/b.clj <<'E'
(ns b (:require a))
(defmacro made [] (str (:x (a/->R 1))))
(def v (made))
E
file $c v2/a.clj <<'E'
(ns a)
(defrecord R [x])
(defn ->R [_] {:x :replaced})
E
tiny_case $c "(prn b/v)"

# records, protocols, reify and multimethods of an edited file, extended and tested by compiled dependents
c=types; prep $c
file $c src/user.clj <<'E'
(ns user (:require b c))
E
file $c src/p.clj <<'E'
(ns p)
(defprotocol Far (far [x]))
E
file $c src/a.clj <<'E'
(ns a (:require p))
(defprotocol P (m [x]) (n [x y]))
(defn helper [x] [:old x])
(defrecord R [x] P (m [_] (helper (mapv (fn [y] (inc y)) [x]))) (n [_ y] y) p/Far (far [_] (helper :far)))
(deftype T [x] P (m [_] (helper x)) (n [this _] this))
(definterface I (go [x]))
(defn make [] (reify P (m [_] (helper :reify)) (n [_ _] 0)))
(defmulti d :k)
(defmethod d :a [_] :a)
E
file $c src/b.clj <<'E'
(ns b (:require [a] [p])
  (:import (a R T I)))
(extend-protocol a/P String (m [s] (a/helper s)) (n [s y] y))
(defmethod a/d :b [_] :b)
(defrecord Mine [] a/P (m [_] :mine) (n [_ _] :mine) p/Far (far [_] :mine-far))
(defn check []
  (let [r (a/->R 1) r2 (R. 2) t (T. 3) i (reify I (go [_ x] (a/helper x)))]
    [(instance? R r) (instance? R r2) (instance? R (a/map->R {:x 1})) (instance? T t) (instance? I i) (instance? T (a/->T 1))
     (satisfies? a/P r) (satisfies? a/P (a/make)) (satisfies? a/P "s") (a/m r) (a/m r2) (a/m t) (a/m (a/make)) (a/m "s")
     (a/m (->Mine)) (p/far r) (.go ^I i 1) (a/d {:k :a}) (a/d {:k :b}) (.m ^a.P r) (= r (a/->R 1)) (pr-str r)]))
E
file $c src/c.clj <<'E'
(ns c (:require [b] [a]))
(def at-load (delay (b/check)))     ; must not run at build, or the edit of helper is not soft
(defn again [] [(b/check) (instance? a.R (a/->R 1)) (= (class (a/->R 1)) a.R) (identical? (:on-interface a/P) a.P)])
E
file $c v2/a.clj <<'E'
(ns a (:require p))
(defprotocol P (m [x]) (n [x y]))
(defn helper [x] [:new x])
(defrecord R [x] P (m [_] (helper (mapv (fn [y] (inc y)) [x]))) (n [_ y] y) p/Far (far [_] (helper :far)))
(defn extra [] (instance? R (->R 1)))
(deftype T [x] P (m [_] (helper x)) (n [this _] this))
(definterface I (go [x]))
(defn make [] (reify P (m [_] (helper :reify2)) (n [_ _] 0)))
(defmulti d :k)
(defmethod d :a [_] :a)
E
mkdir -p "$W/_types"; cp -R "$W/$c/src" "$W/_types/v1"        # tiny_case copies v2 over src
tiny_case $c "(prn @c/at-load (c/again) (a/extra))"

# the same types when nothing loads the edited file during start
c=types_late; prep $c
file $c src/user.clj <<'E'
(ns user)
(defn go [] (require 'b) ((resolve 'b/check)))
E
cp "$W/_types/v1/a.clj" "$W/_types/v1/p.clj" "$W/_types/v1/b.clj" "$W/$c/src/"
mkdir -p "$W/$c/v2"; cp "$W/types/v2/a.clj" "$W/$c/v2/"
file $c src/root.clj <<'E'
(ns root (:require b))
E
# root makes the build compile a and b; start does not load them
file $c src/user.clj <<'E'
(ns user)
(when *compile-files* (require 'root))
(defn go [] (require 'b) ((resolve 'b/check)))
E
tiny_case $c "(prn (user/go))"

# a literal def that a macro elsewhere compiled in, and one that nothing read
c=literal; prep $c
file $c src/user.clj <<'E'
(ns user (:require b))
E
file $c src/a.clj <<'E'
(ns a)
(def read-early 1)
(def read-late 1)
E
file $c src/b.clj <<'E'
(ns b (:require a))
(defmacro early [] a/read-early)
(def x (early))
(defn y [] a/read-late)
E
file $c v2/a.clj <<'E'
(ns a)
(def read-early 2)
(def read-late 2)
E
tiny_case $c "(prn b/x (b/y))"

# a namespace whose name does not match its path: names of its fns are not those of its file
c=refer_comma; prep $c
file $c src/user.clj <<'E'
(ns user (:require b))
E
file $c src/a.clj <<'E'
(ns a)
(defn one [] 1)
E
file $c src/b.clj <<'E'
(ns b (:require [a :refer, :all]))
(defmacro has [] (boolean (ns-resolve 'b 'two)))
(def v (has))
E
file $c v2/a.clj <<'E'
(ns a)
(defn one [] 1)
(defn two [] 2)
E
tiny_case $c "(prn b/v)"

# a macro elsewhere asks whether a var exists
c=resolve_new; prep $c
file $c src/user.clj <<'E'
(ns user (:require b))
E
file $c src/a.clj <<'E'
(ns a)
(defn one [] 1)
E
file $c src/b.clj <<'E'
(ns b (:require a))
(defmacro has-hook [] (boolean (resolve 'a/hook)))
(def v (has-hook))
E
file $c v2/a.clj <<'E'
(ns a)
(defn one [] 1)
(defn hook [] 2)
E
tiny_case $c "(prn b/v)"

# a macro runs a fn of another file while that is compiled: its body must not count as harmless
c=macro_helper; prep $c
file $c src/user.clj <<'X'
(ns user (:require b))
X
file $c src/acme/a.clj <<'X'
(ns acme.a)
(defn helper [] 1)
(defn other [] 1)
X
file $c src/b.clj <<'X'
(ns b (:require [acme.a :as a]))
(defmacro m [] (a/helper))
(def v (m))
X
file $c v2/acme/a.clj <<'X'
(ns acme.a)
(defn helper [] 2)
(defn other [] 2)
X
tiny_case $c "(prn b/v (acme.a/other))"

# *file* and *source-path* while a compiled namespace loads
c=file_var; prep $c
file $c src/user.clj <<'X'
(ns user (:require a.b-c))
X
file $c src/a/b_c.clj <<'X'
(ns a.b-c)
(def f *file*)
(def s *source-path*)
(def here (fn [] *file*))
(def later (here))
(eval '(def in-eval 1))
X
tiny_case $c "(prn a.b-c/f a.b-c/s a.b-c/later (:file (meta #'a.b-c/in-eval)) (:file (meta #'a.b-c/f)))"

# a changed body starts to use a macro that records something another macro compiles in
c=registry; prep $c
file $c src/user.clj <<'X'
(ns user (:require a b))
X
file $c src/m.clj <<'X'
(ns m)
(def seen (atom #{}))
(defmacro tr [k] (swap! seen conj k) k)
(defmacro all [] @seen)
(defmacro wrapped [k] (list 'm/tr k))
X
file $c src/a.clj <<'X'
(ns a (:require [m :refer [tr wrapped]]))
(defn f [] (tr :one))
(defn g [] (wrapped :w))
X
file $c src/b.clj <<'X'
(ns b (:require [m] [a]))
(def keys-seen (m/all))
X
file $c v2/a.clj <<'X'
(ns a (:require [m :refer [tr wrapped]]))
(defn f [] (tr :two))
(defn g [] (wrapped :w))
X
tiny_case $c "(prn (sort b/keys-seen) (a/f))"

# the same through a macro that expands into it, used for the first time by an added fn
c=registry_new; prep $c
cp -R "$W/registry/src/." "$W/$c/src/" 2>/dev/null || { mkdir -p "$W/$c/src"; cp -R "$W/registry/src/." "$W/$c/src/"; }
file $c src/a.clj <<'X'
(ns a (:require [m :refer [tr wrapped]]))
(defn f [] (tr :one))
(defn g [] (wrapped :w))
X
file $c v2/a.clj <<'X'
(ns a (:require [m :refer [tr wrapped]]))
(defn f [] (tr :one))
(defn g [] (wrapped :w))
(defn h [] (wrapped :three))
X
tiny_case $c "(prn (sort b/keys-seen) (a/h))"

# a macro elsewhere compiles in the line of a var; a body above it grows
c=line; prep $c
file $c src/user.clj <<'X'
(ns user (:require b))
X
file $c src/a.clj <<'X'
(ns a)
(defn above [] 1)
(defn marked [] 2)
X
file $c src/b.clj <<'X'
(ns b (:require a))
(defmacro line-of [s] (:line (meta (resolve s))))
(def v (line-of a/marked))
X
file $c v2/a.clj <<'X'
(ns a)
(defn above []
  1)
(defn marked [] 2)
X
tiny_case $c "(prn b/v)"

exit $TFAIL
