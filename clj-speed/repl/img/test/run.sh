#!/bin/bash
# img/test/run.sh [-r ROUNDS] [NAME-FILTER]
# Correctness suite: after every kind of change an image start must behave as a start from source.
# Results in img/test/RESULTS.txt (not kept in the repository). bash 3.2 + BSD tools; needs git, javac, and the jars below in ~/.m2.
HERE=$(cd "$(dirname "$0")" && pwd); I=$HERE/../bin/clj-image
ROUNDS=48
[ "$1" != -r ] || { ROUNDS=$2; shift 2; }
FILTER=$1
T=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-test}
rm -rf "$T"; mkdir -p "$T/probe" "$T/libs" "$T/w"; T=$(cd "$T" && pwd -P)
RESULTS=$HERE/RESULTS.txt
PIN=; command -v taskset >/dev/null 2>&1 && PIN="taskset -c ${TEST_CPUS:-0,1}"
JAVA=${JAVA_HOME:+$JAVA_HOME/bin/}java; JAVA=$(command -v "$JAVA")
JAVAC=${JAVA%java}javac; JAR=${JAVA%java}jar
export CLJ_IMAGE_CACHE=$T/cache CLJ_IMAGE_KEEP=20 CLJ_IMAGE_JOBS=3
M=${M2:-$HOME/.m2/repository}
JARS=
for j in org/clojure/clojure/1.12.7/clojure-1.12.7.jar org/clojure/spec.alpha/0.5.238/spec.alpha-0.5.238.jar \
  org/clojure/core.specs.alpha/0.4.74/core.specs.alpha-0.4.74.jar nrepl/nrepl/1.8.0/nrepl-1.8.0.jar \
  io/github/tonsky/clj-reload/1.0.0/clj-reload-1.0.0.jar org/clojure/tools.namespace/1.5.1/tools.namespace-1.5.1.jar \
  org/clojure/java.classpath/1.1.1/java.classpath-1.1.1.jar org/clojure/tools.reader/1.6.0/tools.reader-1.6.0.jar; do
  [ -f "$M/$j" ] || { echo "missing $M/$j" >&2; exit 2; }
  JARS=$JARS${JARS:+:}$M/$j
done
CP=dev:src:resources:target/classes:$T/libs/mylib.jar:$JARS
CPBASE=$CP

pass=0; fail=0
: > "$RESULTS"
note() { echo "$*" | tee -a "$RESULTS"; }
ok() { pass=$((pass+1)); note "PASS  $1"; }
bad() { fail=$((fail+1)); note "FAIL  $1: $2"; }
wanted() { [ -z "$FILTER" ] || case $1 in *$FILTER*) ;; *) return 1;; esac; }
f() { mkdir -p "$(dirname "$1")"; cat > "$1"; }                    # f FILE <<EOF
sub() { sed "$1" "$2" > "$2.tmp" && cat "$2.tmp" > "$2" && rm "$2.tmp"; }   # sub SEDEXPR FILE
gitc() { git -c user.email=t@t -c user.name=t -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

mklib() {       # mklib VERSION: a library jar with a macro and a function
  local d=$T/libs/src$1; f $d/mylib/core.clj <<EOF
(ns mylib.core)
(defmacro lm [] "lib$1")
(defn lf [] "libf$1")
EOF
  "$JAR" --create --file "$T/libs/mylib.jar" -C $d .
}
jclass() {      # jclass DIR VERSION: a Java class in target/classes
  f $T/jsrc$2/app/J.java <<EOF
package app;
public class J { public static String v() { return "java$2"; } }
EOF
  mkdir -p "$1/target/classes"; "$JAVAC" -d "$1/target/classes" $T/jsrc$2/app/J.java
}

mkbase() {      # the project all cases start from
  local p=$1
  f $p/src/user.clj <<'EOF'
(ns user (:require [app.readers] [app.top]))
EOF
  f $p/src/app/helpers.clj <<'EOF'
(ns app.helpers)
(defn h [] "h1")
EOF
  f $p/src/app/macros.clj <<'EOF'
(ns app.macros (:require [app.helpers :as h]))
(defmacro m [] (str "m1-" (h/h)))
EOF
  f $p/src/app/consts.clj <<'EOF'
(ns app.consts)
(def ^:const K 10)
(definline inl [x] `(+ ~x 1))
(defn inl2 {:inline (fn [x] `(* ~x 2))} [x] (* x 2))
EOF
  f $p/src/app/fns.clj <<'EOF'
(ns app.fns)
(defn f "doc of f" [x] [:f1 x])
(defn boom [] (throw (ex-info "boom" {})))
(defonce once (atom 1))
(defmulti mf :k)
(defmethod mf :a [_] :a1)
(def ^:dynamic *d* :root)
(defn read-d [] *d*)
(def table {:x 1 :y [2 3]})
EOF
  f $p/src/app/proto.clj <<'EOF'
(ns app.proto)
(defprotocol P "doc of P" (pm [x] "doc of pm"))
EOF
  f $p/src/app/rec.clj <<'EOF'
(ns app.rec (:require [app.proto :as p]))
(defrecord R [a] p/P (pm [_] [:R1 a]))
(deftype Ty [a] Object (toString [_] (str "T1-" a)))
EOF
  f $p/src/app/core.clj <<'EOF'
(ns app.core)
(load "core_part")
(defn c [] (part-m))
EOF
  f $p/src/app/core_part.clj <<'EOF'
(in-ns 'app.core)
(defmacro part-m [] "p1")
(defn pf [] (part-m))
EOF
  f $p/src/app/mid.clj <<'EOF'
(ns app.mid
  (:require [app.macros :as m] [app.consts :as c] [app.fns :as fns] [app.proto :as p] [app.rec] [app.core :as core] [app.helpers :as h])
  (:import (app.rec R Ty)))
(def mid-k (+ c/K 1))
(def mid-m (m/m))
(defn mid-inl [x] [(c/inl x) (c/inl2 x)])
(defmacro mm [] (str "mm1-" (h/h)))
(defn mk [] (R. 1))
(defn mty [] (str (Ty. 3)))
(defn mid-f [] (fns/f 1))
(def mid-c (core/c))
(extend-protocol p/P Long (pm [x] [:long1 x]))
EOF
  f $p/src/app/shadow.cljc <<'EOF'
(ns app.shadow)
(def which :cljc)
EOF
  f $p/src/app/readers.clj <<'EOF'
(ns app.readers)
(defn x [v] [:x1 v])
(defn y [v] [:y v])
EOF
  f $p/src/data_readers.clj <<'EOF'
{app/x app.readers/x}
EOF
  f $p/src/app/res.clj <<'EOF'
(ns app.res (:require [clojure.java.io :as io]))
(defmacro slurp-res [n] (some-> (io/resource n) slurp))
(def v (slurp-res "app/data.txt"))
(def missing (slurp-res "app/extra.txt"))
EOF
  f $p/resources/app/data.txt <<'EOF'
data1
EOF
  f $p/src/app/dyn.clj <<'EOF'
(ns app.dyn)
(defmacro needs [] (require 'app.late) (deref (resolve 'app.late/x)))
EOF
  f $p/src/app/late.clj <<'EOF'
(ns app.late)
(def x "late1")
EOF
  f $p/src/app/lazy.clj <<'EOF'
(ns app.lazy)
(def z "z1")
EOF
  f $p/src/app/top.clj <<'EOF'
(ns app.top
  (:require [app.mid :as mid] [app.macros :as m] [app.consts :as c] [app.proto :as p] [app.core] [app.shadow] [app.res] [app.dyn] [app.helpers :as h]
            [clojure.tools.namespace.file :as nsf] [mylib.core :as lib])
  (:import (app.rec R) (app J)))
(def ^:const K2 (inc c/K))
(def early [(some? (resolve 'app.lazy/z)) @(requiring-resolve 'app.lazy/z)])
(def needed (app.dyn/needs))
(defn report []
  {:mid-k mid/mid-k :mid-m mid/mid-m :inl (mid/mid-inl 5) :mm (mid/mm) :rec (pr-str (mid/mk)) :pm (p/pm (mid/mk)) :long (p/pm 5)
   :f (mid/mid-f) :core mid/mid-c :part (app.core/pf) :macro (m/m) :K K2 :inst (instance? R (mid/mk)) :ty (mid/mty)
   :shadow app.shadow/which :reader #app/x 1 :res [app.res/v app.res/missing] :early early :needed needed
   :java (J/v) :lib [(lib/lm) (lib/lf)] :libns (nsf/clojure-file? (java.io.File. "a.clj"))})
EOF
  jclass $p 1
  f $p/.gitignore <<'EOF'
target/
.nrepl-port
EOF
}

# ---- probes (run as scripts, never compiled)
f $T/probe/main.clj <<'EOF'
(require '[clojure.repl :as repl] '[clojure.java.io :as io])
(require 'app.top)
(prn (into (sorted-map) (app.top/report)))
(doseq [v [#'app.fns/f #'app.fns/boom #'app.fns/once #'app.fns/mf #'app.fns/*d* #'app.fns/table #'app.proto/P #'app.proto/pm
           #'app.rec/->R #'app.rec/map->R #'app.consts/K #'app.consts/inl #'app.mid/mm #'app.mid/mid-k #'app.top/report #'app.core/part-m
           #'app.core/pf #'app.core/c]]
  (prn v (select-keys (meta v) [:file :line :column :doc :arglists :macro :dynamic :const :private])))
(print (with-out-str (repl/source app.fns/f) (repl/source app.core/pf) (repl/source app.mid/mm) (repl/doc app.proto/P)))
(prn (try (app.fns/boom) (catch Exception e (vec (for [^StackTraceElement s (.getStackTrace e) :when (re-find #"^app\." (.getClassName s))]
                                                   [(.getClassName s) (.getFileName s) (.getLineNumber s)])))))
(doseq [r ["app/fns.clj" "app/data.txt" "app/J.class" "data_readers.clj"]] (prn (str (io/resource r))))
(prn (with-redefs [app.fns/f (fn [_] :redef)] (app.mid/mid-f)) (app.mid/mid-f))
(alter-var-root #'app.fns/f (fn [g] (fn [x] [:wrapped (g x)])))
(prn (app.mid/mid-f))
(def seen (atom []))
(add-watch #'app.fns/table :w (fn [_ _ o n] (swap! seen conj [o n])))
(alter-var-root #'app.fns/table assoc :z 1)
(prn @seen (binding [app.fns/*d* :bound] (app.fns/read-d)) (app.fns/read-d))
(prn @app.fns/once (app.fns/mf {:k :a}) (keys (methods app.fns/mf)) (satisfies? app.proto/P (app.mid/mk)) (:on-interface app.proto/P))
(prn (count (filter #(re-find #"^app" (str %)) (loaded-libs))))
(prn (sort (map str (keys (:sigs app.proto/P)))))
EOF
f $T/probe/reload.clj <<'EOF'
;; redefinition and reload after the initial load
(require 'app.top 'app.proto 'app.rec)
(defn show [] (prn (into (sorted-map) (app.top/report))))
(def old (app.mid/mk))
(show)
(defn edit [file a b] (spit file (.replace (slurp file) a b)))
(edit "src/app/helpers.clj" "h1" "h2")
(require 'app.top :reload) (show)
(require 'app.mid :reload) (require 'app.top :reload) (show)
(edit "src/app/macros.clj" "m1-" "m2-")
(edit "src/app/core_part.clj" "p1" "p2")
(edit "src/app/consts.clj" "K 10" "K 20")
(require 'app.top :reload-all) (show)
(prn (instance? app.rec.R old) (try (app.proto/pm old) (catch Exception e (.getSimpleName (class e)))))
(eval '(defrecord R2 [a]))
(in-ns 'app.rec)
(defrecord R [a b] app.proto/P (pm [_] [:R-redefined a b]))
(in-ns 'user)
(prn (app.proto/pm (eval '(app.rec.R. 1 2))) (app.proto/pm old))
(in-ns 'app.proto)
(defprotocol P (pm [x]) (pm2 [x]))
(in-ns 'user)
(prn (try (app.proto/pm old) (catch Exception e (.getSimpleName (class e)))) (app.proto/pm 1))
EOF
for tool in cljreload toolsns; do
  if [ $tool = cljreload ]; then
    init="(require '[clj-reload.core :as r]) (r/init {:dirs [\"src\" \"dev\"] :no-reload '#{user}})"; reload="(r/reload)"
  else
    init="(require '[clojure.tools.namespace.repl :as r]) (r/set-refresh-dirs \"src\" \"dev\")"; reload="(r/refresh)"
  fi
  f $T/probe/$tool.clj <<EOF
(require 'app.top)
$init
(defn show [] (prn (into (sorted-map) ((resolve 'app.top/report)))))
(show)
(defn edit [file a b] (Thread/sleep 1100) (spit file (.replace (slurp file) a b)))
(edit "src/app/helpers.clj" "h1" "h2")
(prn (class $reload)) (show)
(edit "src/app/consts.clj" "K 10" "K 30")
(edit "src/app/rec.clj" ":R1" ":R2")
(edit "src/app/late.clj" "late1" "late2")
$reload (show)
(edit "src/app/proto.clj" "doc of P" "new doc")
(edit "src/app/core_part.clj" "p1" "p3")
$reload (show)
(prn (:doc (meta (resolve 'app.proto/P))))
EOF
done

# ---- running and comparing
build() {       # build DIR [OPTIONS...]
  local d=$1; shift
  $PIN "$I" build --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" "$@" > "$T/build.log" 2>&1 || { bad "build of $d" "see $T/build.log"; tail -30 "$T/build.log"; return 1; }
}
run_src() {     # run_src DIR PROBE
  (cd "$1" && $PIN "$JAVA" -Xss4m -cp "$CP" clojure.main "$2" > "$T/src.out" 2> "$T/src.err"); src_rc=$?
}
run_img() {
  CLJ_IMAGE_JVM_OPTS="-Dimg.log=true $XOPTS" $PIN "$I" start --project "$1" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" -- "$2" > "$T/img.out" 2> "$T/img.err"; img_rc=$?
  from_image=$(sed -n 's/.*preloaded; units from image \([0-9]*\),.*/\1/p' "$T/img.err")
  from_source=$(sed -n 's/.*preloaded; units from image [0-9]*, from source \([0-9]*\).*/\1/p' "$T/img.err")
}
# the first line of the root cause, without what differs between a class load and a source load
cause() { sed -n 's/^Caused by: //p' "$1" | tail -1 | sed 's/, compiling at.*//' | cut -c1-200; }
# compare NAME DIR [PROBE [EXPECT]]: EXPECT = image (default) | plain | any; image:N = exactly N units from source
compare() {
  local name=$1 d=$2 probe=${3:-main} expect=${4:-image} why=
  rm -rf "$T/snap"; cp -Rp "$d" "$T/snap"
  run_src "$d" "$T/probe/$probe.clj"
  sub 's/ in [0-9]* ms//' "$T/src.out"
  rm -rf "$d"; cp -Rp "$T/snap" "$d"
  run_img "$d" "$T/probe/$probe.clj"
  sub 's/ in [0-9]* ms//' "$T/img.out"
  rm -rf "$d"; mv "$T/snap" "$d"
  case $expect in
    image*) if grep -q 'loading from source' "$T/img.err"; then why="image not used: $(grep 'loading from source' "$T/img.err" | head -1)"
            elif [ $img_rc = 0 ] && [ "${from_image:-0}" = 0 ] && ! grep -q 'changed file(s), from .* on in load order' "$T/img.err"; then why="nothing came from the image"; fi
            # image:0 = nothing is different from what the image was built from (units that always load from source may be among its units)
            case $expect in image:0) ! grep -q 'changed file(s)' "$T/img.err" || why="$why; $(grep 'changed file(s)' "$T/img.err"), expected none";;
              image:*) [ "$from_source" = "${expect#image:}" ] || why="$why; $from_source units from source, expected ${expect#image:}";; esac;;
    plain) grep -q 'loading from source' "$T/img.err" || why="expected a plain start";;
  esac
  if [ $src_rc != $img_rc ]; then why="$why; exit status source $src_rc image $img_rc"; fi
  cmp -s "$T/src.out" "$T/img.out" || why="$why; output differs: $(diff "$T/src.out" "$T/img.out" | head -6 | cut -c1-300)"
  if [ $src_rc != 0 ] && [ "$(cause "$T/src.err")" != "$(cause "$T/img.err")" ]; then
    why="$why; cause source '$(cause "$T/src.err")' image '$(cause "$T/img.err")'"
  fi
  if [ -z "$why" ]; then ok "$name"; else bad "$name" "$why"; cp "$T/img.err" "$T/fail-$pass-$fail.err"; fi
}
fresh() { d=$T/w/$1; rm -rf "$d"; cp -R "$T/base" "$d"; }

# ================================================================
mklib 1
mkbase "$T/base"
(cd "$T/base" && gitc init && gitc add -A && gitc commit -m base)
build "$T/base" || exit 1
run_src "$T/base" "$T/probe/main.clj"; cp "$T/src.out" "$T/base.out"
[ $src_rc = 0 ] || { echo "the probe fails from source:"; cat "$T/src.err"; exit 1; }

# edit NAME COMMANDS: a sibling copy of the project, changed; the change must be visible from source and the image start must agree
edit() {
  wanted "$1" || return 0
  local name=$1 expect=${3:-image}
  fresh "$name"; (cd "$d" && eval "$2")
  compare "$name" "$d" main "$expect"
  if [ $src_rc = 0 ] && [ "$4" != same ]; then
    sed "s|$d|@D|g" "$T/src.out" > "$T/a"; sed "s|$T/base|@D|g" "$T/base.out" > "$T/b"
    ! cmp -s "$T/a" "$T/b" || bad "$name" "the edit is not observable, the case tests nothing"
  fi
}

edit unchanged-copy        ':' image:0 same
edit touched               'sleep 1; touch src/app/*.clj resources/app/data.txt' image:0 same
edit function              'sub s/:f1/:f2/ src/app/fns.clj'
edit macro                 'sub s/m1-/m2-/ src/app/macros.clj'
edit macro-helper-2-levels 'sub s/h1/h2/ src/app/helpers.clj'
edit protocol              'sub "s/(pm \[x\] \"doc of pm\")/(pm [x] \"doc of pm\") (pm2 [x])/" src/app/proto.clj'
edit record                'sub "s/:R1 a/:R2 a/" src/app/rec.clj'
edit record-field          'sub "s/defrecord R \[a\]/defrecord R [a b]/" src/app/rec.clj; sub "s/(R. 1)/(R. 1 2)/" src/app/mid.clj'
edit deftype               'sub s/T1-/T2-/ src/app/rec.clj'
edit definline             'sub "s/(+ ~x 1)/(+ ~x 100)/" src/app/consts.clj'
edit inline-fn             'sub "s/(\* ~x 2)/(* ~x 3)/; s/(\* x 2)/(* x 3)/" src/app/consts.clj'
edit const                 'sub "s/K 10/K 99/" src/app/consts.clj'
edit part-file             'sub s/p1/p2/ src/app/core_part.clj'
edit same-size-and-mtime   'cp -p src/app/helpers.clj ../ref; sub s/h1/h7/ src/app/helpers.clj; touch -r ../ref src/app/helpers.clj'
edit deleted-ns            'rm src/app/shadow.cljc'
edit renamed-ns            'mv src/app/late.clj src/app/later.clj; sub s/app.late/app.later/ src/app/later.clj; sub s/app.late/app.later/g src/app/dyn.clj' image same
edit renamed-ns-broken     'mv src/app/helpers.clj src/app/helpers2.clj'
edit new-clj-shadows-cljc  'echo "(ns app.shadow) (def which :clj)" > src/app/shadow.clj'
edit new-file-shadows-lib  'mkdir -p src/clojure/tools/namespace; echo "(ns clojure.tools.namespace.file) (defn clojure-file? [_] :mine)" > src/clojure/tools/namespace/file.clj'
edit new-file-earlier-dir  'mkdir -p dev/app; sed s/h1/h-dev/ src/app/helpers.clj > dev/app/helpers.clj'
edit moved-source-dir      'mkdir -p dev/app; mv src/app/fns.clj dev/app/fns.clj' image
edit data-readers          'sub "s|app.readers/x|app.readers/y|" src/data_readers.clj' any
edit data-reader-fn        'sub s/:x1/:x2/ src/app/readers.clj'
edit resource-by-macro     'echo data2 > resources/app/data.txt'
edit resource-appears      'echo extra > resources/app/extra.txt'
edit resource-removed      'rm resources/app/data.txt'
edit macro-required-lib    'sub s/late1/late2/ src/app/late.clj'
edit lazy-resolved-lib     'sub s/z1/z2/ src/app/lazy.clj'
edit java-class            'jclass . 2' any
# a stock "compile" into target/classes after the image was built: the edit of the source must still win
edit stale-aot-class-appears 'mkdir -p target/classes; touch -t 200001010000 src/app/fns.clj; "$JAVA" -Dclojure.compile.path=target/classes -cp "$CP:target/classes" clojure.main -e "(compile (quote app.fns))" >/dev/null; sleep 1; sub s/:f1/:f2/ src/app/fns.clj' any
edit error-in-namespace    'echo "(throw (ex-info \"broken\" {}))" >> src/app/macros.clj'
edit syntax-error          'echo "(defn" >> src/app/rec.clj'
edit no-user-clj           'rm src/user.clj' image same
edit user-without-ns       'echo "(require (quote app.readers) (quote app.top)) (def from-user (str *ns*))" > src/user.clj' image same
edit user-throws           'echo "(throw (ex-info \"user is broken\" {}))" >> src/user.clj'

# the encoding part of the locale is not part of the image key (Python sets LC_CTYPE for its children)
if wanted locale; then
  fresh locale
  ( unset LC_ALL LC_CTYPE LANG; export CLJ_IMAGE_CACHE=$T/cache-locale; build "$d" )
  ( unset LC_ALL LANG; export CLJ_IMAGE_CACHE=$T/cache-locale LC_CTYPE=C.UTF-8
    "$I" start --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" -- "$T/probe/main.clj" > "$T/img.out" 2> "$T/img.err" )
  [ $? = 0 ] && [ -s "$T/img.out" ] && ! grep -q 'loading from source' "$T/img.err" && ok locale-encoding-only || bad locale-encoding-only "$(grep clj-image "$T/img.err")"
fi

simple() { wanted "$1" || return 0; fresh "$1"; compare "$1" "$d" "$2" "${3:-image}"; }
simple reload-redefine reload
simple clj-reload cljreload
simple tools-namespace-refresh toolsns

# a unit loaded a second time while the start loads, with an image built from nothing and from cached units
if wanted load-twice; then
  fresh load-twice
  printf '(ns app.cnt)\n(defonce n (atom 0))\n' > "$d/src/app/cnt.clj"
  printf '(ns app.twice (:require [app.cnt]))\n(swap! app.cnt/n inc)\n' > "$d/src/app/twice.clj"
  printf "(ns app.again (:require [app.cnt] [app.twice]))\n(require 'app.twice :reload)\n(load \"twice\")\n(def seen (deref app.cnt/n))\n" > "$d/src/app/again.clj"
  echo "(require 'app.again)" >> "$d/src/user.clj"
  echo '(prn app.again/seen)' > "$T/probe/twice.clj"
  build "$d" && compare load-twice "$d" twice
  echo '(def more 1)' >> "$d/src/app/again.clj"
  build "$d" && compare load-twice-cached "$d" twice
fi

# user.clj cases with their own image
if wanted built-without-ns-user; then
  fresh built-nouser; echo "(require (quote app.readers) (quote app.top)) (def from-user (str *ns*))" > "$d/src/user.clj"
  build "$d" && compare built-without-ns-user "$d" main image
fi
if wanted built-without-user; then
  fresh built-nouser2; rm "$d/src/user.clj"; build "$d" && compare built-without-user "$d" main any
fi

# equal strings and symbol names in constants are one object, as the constant pool of a class makes them
if wanted constants-identity; then
  fresh constants-identity
  f $d/src/app/lits.clj <<'EOF'
(ns app.lits)
(defn a [] "lit")
(defn b [] ["lit" 'sym 'n/sym {:k "lit" "lit" 'n/other} #{"lit"} '("lit" (sym "lit"))])
(defn c [] ['sym "lit"])
(defn ^{:doc2 "lit"} d ([] {:x ["lit"]}) ([x] (case x "lit" 'sym nil)))
(def e ["lit" {:k "lit"}])     ; a symbol here: not shared from source, shared by the image (as by stock AOT)
(def f "lit")
(defmacro m [] "lit")
(defn g [] (m))
EOF
  f $T/probe/lits.clj <<'EOF'
(require 'app.lits)
(defn objs [x] (cond (string? x) [[:s x]] (symbol? x) (cond-> [[:n (name x)]] (namespace x) (conj [:ns (namespace x)])) (coll? x) (mapcat objs (sort-by pr-str (seq x))) :else nil))
(doseq [s '[a b c d e f g]]
  (let [v (ns-resolve 'app.lits s) x (if (fn? @v) (@v) @v)]
    (println s (for [[k o] (objs x)] [k o (identical? o (.intern ^String o))]))))
(println (identical? (:doc2 (meta #'app.lits/d)) "lit") (identical? (app.lits/d "lit") nil))
EOF
  PRELOAD=nrepl.server,app.lits
  build "$d" && compare constants-identity "$d" lits image:0
  echo '(def more 1)' >> $d/src/app/lits.clj
  compare constants-identity-from-source "$d" lits image
  PRELOAD=
fi

# files that set! what clojure.main binds, and vars made by eval
if wanted repl-bindings; then
  fresh repl-bindings
  f $d/src/app/noassert.clj <<'EOF'
(ns app.noassert (:require [app.fns]))
(set! *assert* false)
(set! *print-length* 5)
(defn na [x] (assert x) :no-assert)
(eval (read-string "(defn by-eval [] 1)"))
(do (def before 1)
    (eval '(defn by-eval2 [] 2)))
EOF
  f $d/src/app/after.clj <<'EOF'
(ns app.after (:require [app.noassert]))
(defn aa [x] (assert x) :no-assert-either)
EOF
  f $T/probe/replb.clj <<'EOF'
(require 'app.noassert 'app.after)
(println (app.noassert/na nil) (app.after/aa nil) )
(doseq [v [#'app.noassert/by-eval #'app.noassert/by-eval2 #'app.noassert/before]] (println ((juxt :line :column :file) (meta v))))
(println (try (require 'app.broken) (catch Throwable t (.getMessage (or (.getCause t) t)))))
EOF
  PRELOAD=nrepl.server,app.after
  build "$d" && compare repl-bindings "$d" replb image:0
  echo '(def more 1)' >> $d/src/app/noassert.clj
  compare repl-bindings-edited "$d" replb image
  printf '(ns app.broken)
(def x (/ 1 0))
' > $d/src/app/broken.clj
  PRELOAD=nrepl.server,app.broken,app.after
  build "$d" && compare repl-bindings-broken-preload "$d" replb image
  PRELOAD=
fi

# ---- git worktrees
if wanted worktree; then
  git -C "$T/base" worktree add -q "$T/wt1" -b b1
  jclass "$T/wt1" 1
  compare worktree-identical "$T/wt1" main image:0
  git -C "$T/base" worktree add -q "$T/wt2" -b b2
  (cd "$T/wt2" && sub s/h1/h-wt2/ src/app/helpers.clj && rm src/app/shadow.cljc && echo "(ns app.shadow) (def which :new)" > src/app/shadow.clj &&
    mv src/app/late.clj src/app/later.clj && sub s/app.late/app.later/ src/app/later.clj && sub s/app.late/app.later/g src/app/dyn.clj &&
    sub s/late1/late2/ src/app/later.clj && echo data-wt2 > resources/app/data.txt && gitc add -A && gitc commit -m wt2)
  jclass "$T/wt2" 1
  git -C "$T/base" worktree add -q "$T/wt3" -b b3
  (cd "$T/wt3" && sub "s|app.readers/x|app.readers/y|" src/data_readers.clj && echo data-wt3 > resources/app/data.txt)
  jclass "$T/wt3" 2
  compare worktree-data-readers-and-class "$T/wt3" main any
  grep -q ':java "java2"' "$T/img.out" && grep -q ':reader \[:y 1\]' "$T/img.out" && grep -q data-wt3 "$T/img.out" && ok worktree-own-class-reader-resource || bad worktree-own-class-reader-resource "$(head -1 $T/img.out)"
  compare worktree-changed "$T/wt2" main image
  grep -q "$T/wt2/src/app/fns.clj" "$T/img.out" && grep -q "$T/wt2/target/classes/app/J.class" "$T/img.out" && ! grep -q "$T/base/" "$T/img.out" &&
    ok worktree-paths-are-own || bad worktree-paths-are-own "$(grep file: "$T/img.out")"
  compare worktree-reload "$T/wt2" reload image
  compare worktree-clj-reload "$T/wt2" cljreload image
  # the sibling the image was built in is edited, then gone
  cp -Rp "$T/base" "$T/base.keep"
  sub s/:f1/:f-sibling/ "$T/base/src/app/fns.clj"; echo sibling > "$T/base/resources/app/data.txt"; jclass "$T/base" 3
  compare worktree-after-sibling-edit "$T/wt1" main image:0
  mv "$T/base" "$T/base.gone"
  compare worktree-after-sibling-deleted "$T/wt1" main any      # git no longer works in wt1: the newest image is taken
  compare worktree-sibling-deleted-changed "$T/wt2" main image
  rm -rf "$T/base.gone"; mv "$T/base.keep" "$T/base"
  # its own image, then branch switches back and forth
  build "$T/wt2" && compare worktree-own-image "$T/wt2" main image:0
  compare sibling-picks-its-image "$T/wt1" main image:0
  for b in b2 b1 b2; do
    (cd "$T/wt1" && git checkout -q --ignore-other-worktrees $b)
    compare "branch-switch-to-$b" "$T/wt1" main image:0
  done
  (cd "$T/wt1" && git checkout -q b1)
fi

# ---- three builds from three worktrees at the same time
if wanted concurrent; then
  for n in 1 2 3; do fresh conc$n; sub s/h1/h-conc$n/ "$d/src/app/helpers.clj"; sub s/:f1/:f-conc$n/ "$d/src/app/fns.clj"; done
  for n in 1 2 3; do "$I" build --project "$T/w/conc$n" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" > "$T/conc$n.log" 2>&1 & eval pid$n=$!; done
  r=0; wait $pid1 || r=1; wait $pid2 || r=1; wait $pid3 || r=1
  [ $r = 0 ] && ok concurrent-builds || bad concurrent-builds "$(tail -5 $T/conc?.log)"
  for n in 1 2 3; do compare concurrent-start-$n "$T/w/conc$n" main image:0; done
  [ -z "$(ls -d "$T"/cache/slot-* "$T"/cache/gc.lock 2>/dev/null)" ] && ok locks-released || bad locks-released "$(ls "$T/cache")"
fi

# ---- the same directory again: files edited while an image of them is being built
if wanted edit-during-build; then
  fresh during
  # a macro that takes its time, so that an edit of an already read file and of a not yet read one fall inside the build
  printf '(ns app.slow)\n(defmacro nap [] (spit "napping" "") (Thread/sleep 4000) 1)\n(def n (nap))\n' > "$d/src/app/slow.clj"
  sub "s/app.top\]/app.top] [app.slow]/" "$d/src/user.clj"
  "$I" build --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" > "$T/during.log" 2>&1 & bp=$!
  n=0; while [ ! -f "$d/napping" ] && [ $n -lt 200 ]; do sleep 0.1; n=$((n+1)); done
  sub s/h1/h-during/ "$d/src/app/helpers.clj"; echo during > "$d/resources/app/data.txt"; sub s/z1/z-during/ "$d/src/app/lazy.clj"
  wait $bp && compare edit-during-build "$d" main image || bad edit-during-build "build failed: $(tail -5 $T/during.log)"
  sub s/h-during/h1/ "$d/src/app/helpers.clj"; echo data1 > "$d/resources/app/data.txt"; sub s/z-during/z1/ "$d/src/app/lazy.clj"
  compare edit-during-build-reverted "$d" main any
  build "$d" && compare edit-during-build-rebuilt "$d" main image:0
fi

# ---- AOT classes already in target/classes when the image is built
if wanted built-with-aot-class; then
  fresh aot; (cd "$d" && "$JAVA" -Dclojure.compile.path=target/classes -cp "$CP" clojure.main -e "(compile (quote app.fns))" >/dev/null)
  sleep 1; sub s/:f1/:f2/ "$d/src/app/fns.clj"
  build "$d"; compare built-with-aot-class "$d" main any
  grep -q ':f \[:f2 1\]' "$T/img.out" || bad built-with-aot-class "stale: $(head -1 $T/img.out)"
fi

# ---- a macro that loads a namespace only if it is there
if wanted optional-lib; then
  fresh optional
  printf '(ns app.opt)\n(defmacro has [] (try (require (quote app.extra)) @(resolve (quote app.extra/v)) (catch java.io.FileNotFoundException _ :none)))\n(def v (has))\n' > "$d/src/app/opt.clj"
  sub "s/app.top\\]/app.top] [app.opt]/" "$d/src/user.clj"
  echo "(require 'app.opt) (prn app.opt/v)" > "$T/probe/opt.clj"
  build "$d"; compare optional-lib-absent "$d" opt image
  printf '(ns app.extra)\n(def v :here)\n' > "$d/src/app/extra.clj"; compare optional-lib-appears "$d" opt image
  grep -q '^:here' "$T/img.out" || bad optional-lib-appears "stale: $(cat $T/img.out)"
  build "$d"; compare optional-lib-rebuilt "$d" opt image:0
  rm "$d/src/app/extra.clj"; compare optional-lib-gone-again "$d" opt image
fi

# ---- a macro that lists a resource directory
if wanted resource-listing; then
  fresh listing; mkdir -p "$d/resources/app/listing"; echo 1 > "$d/resources/app/listing/one"
  printf '(ns app.listing (:require [clojure.java.io :as io]))\n(defmacro cnt [] (count (.list (io/file (io/resource "app/listing")))))\n(def n (cnt))\n' > "$d/src/app/listing.clj"
  sub "s/app.top\\]/app.top] [app.listing]/" "$d/src/user.clj"
  echo "(require 'app.listing) (prn app.listing/n)" > "$T/probe/listing.clj"
  build "$d"; compare resource-listing-unchanged "$d" listing image
  echo 2 > "$d/resources/app/listing/two"; compare resource-listing-new-file "$d" listing image
  grep -q '^2' "$T/img.out" || bad resource-listing-new-file "stale: $(cat $T/img.out)"
fi

# ---- macros that put the worktree's path, or a system property, into the code
if wanted embedded-path; then
  fresh emb1
  printf '(ns app.where (:require [clojure.java.io :as io]))\n(defmacro here [] (str (io/resource "app/data.txt")))\n(defmacro pwd [] (System/getProperty "user.dir"))\n(def at [(here) (pwd)])\n' > "$d/src/app/where.clj"
  sub "s/app.top\]/app.top] [app.where]/" "$d/src/user.clj"
  echo '(require (quote app.where)) (prn app.where/at)' > "$T/probe/where.clj"
  build "$d"
  rm -rf "$T/w/emb2"; cp -R "$d" "$T/w/emb2"
  compare embedded-path-own "$d" where image
  compare embedded-path-sibling "$T/w/emb2" where image
  if wanted embedded-path; then
    printf '(ns app.prop)\n(defmacro p [] (System/getProperty "my.prop" "unset"))\n(def v (p))\n' > "$d/src/app/prop.clj"
    sub "s/app.where\]/app.where] [app.prop]/" "$d/src/user.clj"; echo '(require (quote app.prop)) (prn app.prop/v)' > "$T/probe/prop.clj"
    build "$d" -- -Dmy.prop=one; build "$d" -- -Dmy.prop=two
    for v in one two; do
      o=$(CLJ_IMAGE_JVM_OPTS=-Dimg.log=true "$I" start --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" -- -Dmy.prop=$v -- "$T/probe/prop.clj" 2>"$T/img.err")
      [ "$o" = "\"$v\"" ] && ! grep -q 'loading from source' "$T/img.err" && ok system-property-$v || bad system-property-$v "got $o $(tail -3 $T/img.err)"
    done
  fi
fi

# ---- when the image must not or cannot be used
plain() {       # plain NAME DIR: must start from source, say why in one line, and behave the same
  compare "$1" "$2" main plain
  [ "$(grep -c '^clj-image:' "$T/img.err")" = 1 ] || bad "$1" "stderr: $(grep clj-image "$T/img.err")"
}
if wanted unusable; then
  fresh unusable
  # other jars: an image made for related jars may be used (without its class cache); behaviour must be that of source
  "$JAR" --create --file "$T/libs/extra.jar" -C "$T/libs/src1" .
  CP=$CPBASE:$T/libs/extra.jar; compare jars-added "$d" main any
  CP=${CPBASE%:*}; compare jars-removed "$d" main any; CP=$CPBASE
  cp -p "$T/libs/mylib.jar" "$T/libs/mylib.keep"; sleep 1; mklib 2
  compare jars-replaced "$d" main any
  grep -q lib2 "$T/img.out" || bad jars-replaced "stale: the new library is not in the output"
  mv "$T/libs/mylib.keep" "$T/libs/mylib.jar"
  mkdir -p "$T/libs/first/mylib"; printf '(ns mylib.core)\n(defmacro lm [] "shadow")\n(defn lf [] "shadowf")\n' > "$T/libs/first/mylib/core.clj"
  "$JAR" --create --file "$T/libs/first.jar" -C "$T/libs/first" .
  CP=dev:src:resources:target/classes:$T/libs/first.jar:$T/libs/mylib.jar:$JARS; compare jars-shadowing-added "$d" main any
  grep -q shadow "$T/img.out" || bad jars-shadowing-added "stale: the earlier jar does not win"
  CP=$CPBASE
  CP=resources:dev:src:target/classes:$T/libs/mylib.jar:$JARS
  compare unusable-dirs-reordered "$d" main any
  CP=$CPBASE
  # another java launcher (another JDK)
  jh=$(cd "${JAVA%/bin/java}" && pwd -P); mkdir -p "$T/jdk2/bin"; cp "$jh/bin/java" "$T/jdk2/bin/java"
  for x in lib conf release; do ln -s "$jh/$x" "$T/jdk2/$x"; done
  o=$("$I" start --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" --java "$T/jdk2/bin/java" -- "$T/probe/main.clj" 2>"$T/img.err")
  grep -q 'loading from source' "$T/img.err" && [ -n "$o" ] && ok unusable-other-java || bad unusable-other-java "$(cat $T/img.err)"
  o=$("$I" start --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" -- -Xmx600m -- "$T/probe/main.clj" 2>"$T/img.err")
  grep -q 'loading from source' "$T/img.err" && [ -n "$o" ] && ok unusable-other-options || bad unusable-other-options "$(cat $T/img.err)"

  # damage, on a private cache
  export CLJ_IMAGE_CACHE=$T/cache2
  build "$d"
  g=$(dirname "$(ls "$T"/cache2/images/*/gen-*/meta | head -1)"); cp -Rp "$g" "$T/gen.keep"
  restore() { rm -rf "$g"; cp -Rp "$T/gen.keep" "$g"; }
  compare damaged-nothing "$d" main image
  head -c 100 "$T/gen.keep/image.idx" > "$g/image.idx"; plain damaged-idx-truncated "$d"; restore
  head -c 5000 "$T/gen.keep/image.jar" > "$g/image.jar"; plain damaged-jar-truncated "$d"; restore
  rm "$g/image.cls"; plain damaged-cls-missing "$d"; restore
  rm "$g/app.aot"; compare damaged-aot-missing "$d" main image; restore
  head -c 100000 "$T/gen.keep/app.aot" > "$g/app.aot"; compare damaged-aot-truncated "$d" main image; restore
  # same size, other content: the JVM rejects the cache, or the index does
  printf 'XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX' | dd of="$g/app.aot" conv=notrunc 2>/dev/null; compare damaged-aot-header "$d" main image; restore
  printf 'XXXX' | dd of="$g/image.idx" conv=notrunc 2>/dev/null; compare damaged-idx-same-size "$d" main any; restore
  echo garbage > "$g/meta"; plain damaged-meta "$d"; restore
  rm "$g/meta"; plain damaged-unpublished "$d"; restore
  export CLJ_IMAGE_CACHE=$T/cache
fi

# ---- code that the build got wrong once, and code it cannot compile
if wanted compiler; then
  v=$T/w/compiler; mkdir -p "$v/src"; cc=$T/cache-compiler; cj=
  for x in $(echo "$CPBASE" | tr ':' ' '); do case $x in */clojure-1.*|*/spec.alpha-*|*/core.specs.alpha-*) cj=$cj:$x;; esac; done
  # a long on the stack across an if, in a class with stack map frames (Operand stack overflow in milestone 02)
  cat > "$v/src/user.clj" <<'EOF'
(ns user (:require odd uses-odd fine))
(defn g [x] x)
(defn f [{:keys [b]} z] (let [s (if (zero? (rand-int 2)) -1 1)] (g (* s (rand-int (int (* 0.1 b)))))))
(defn d [{:keys [b]} z] (let [s (if (zero? (rand-int 2)) -1.5 1.5)] (g (* s (rand-int (int (* 0.1 b)))))))
EOF
  # an object that evaluation accepts as a constant and a class file cannot hold
  echo '(ns odd) (defmacro lock [] (Object.)) (def a-lock (lock)) (defn odd-fn [] (class a-lock)) (defrecord Odd [x])' > "$v/src/odd.clj"
  echo '(ns uses-odd (:require [odd]) (:import (odd Odd))) (defn mk [x] (Odd. x))' > "$v/src/uses_odd.clj"
  echo '(ns fine) (defn ok [] :ok)' > "$v/src/fine.clj"
  if (cd "${I%/*}" && ./${I##*/} build --project "$v" --cache "$cc" --preload '' --cp "src$cj") > "$T/build.log" 2>&1; then ok compiler-build; else bad compiler-build "$(tail -5 "$T/build.log" | cut -c1-300)"; fi
  grep -q 'not in the image.* odd ' "$T/build.log" && ok compiler-unit-reported || bad compiler-unit-reported "$(tail -5 "$T/build.log" | cut -c1-300)"
  o=$(CLJ_IMAGE_JVM_OPTS=-Dimg.report=$T/report "$I" start --project "$v" --cache "$cc" --preload '' --cp "src$cj" -- -e '[(user/f {:b 1} 1) (user/d {:b 1} 1) (= Object (odd/odd-fn)) (= (odd/->Odd 1) (uses-odd/mk 1)) (fine/ok)]' 2>"$T/img.err")
  [ "$o" = '[0 0.0 true true :ok]' ] || [ "$o" = '[0 -0.0 true true :ok]' ] && ok compiler-run || bad compiler-run "$o $(cat "$T/img.err")"
  [ "$(cat "$T/report")" = "3 4" ] && ok compiler-others-from-image || bad compiler-others-from-image "$(cat "$T/report")"
fi

# ---- leinlaunch plan file
if wanted plan; then
  fresh plan
  tab=$(printf '\t')
  plan=$T/x.plan
  { echo "leinlaunch-plan${tab}1"; echo "key${tab}k"; echo "cwd${tab}$d"
    for a in "$JAVA" -classpath @CP@ -Dplan.flag=a\\\\b clojure.main -i @INIT@ "$T/probe/plan.clj"; do echo "arg${tab}$a"; done
    IFS=:; for e in $CP; do echo "cp${tab}$e"; done; unset IFS
    echo "init${tab}/nonexistent/init.clj${tab}(def from-init 42)\\n(def init-file \"/nonexistent/init.clj\")\\n"
    echo "setenv${tab}PLAN_ENV${tab}yes"; echo "end${tab}x"; } > "$plan"
  echo '(require (quote app.top)) (prn from-init (System/getenv "PLAN_ENV") (System/getProperty "plan.flag") (not= init-file "/nonexistent/init.clj") (:macro (app.top/report)))' > "$T/probe/plan.clj"
  o=$("$I" start --cache "$T/cache" --plan "$plan" 2>"$T/img.err"); [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && ok plan-without-image || bad plan-without-image "$o $(cat $T/img.err)"
  $PIN "$I" build --cache "$T/cache" --preload "${PRELOAD:-nrepl.server}" --plan "$plan" > "$T/build.log" 2>&1 || bad plan-build "$(tail -5 $T/build.log)"
  o=$(CLJ_IMAGE_JVM_OPTS=-Dimg.log=true "$I" start --cache "$T/cache" --preload "${PRELOAD:-nrepl.server}" --plan "$plan" 2>"$T/img.err")
  [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && ! grep -q 'loading from source' "$T/img.err" && ok plan-with-image || bad plan-with-image "$o $(cat $T/img.err)"
  o=$(cd "$d" && CLJ_IMAGE_CACHE=$T/cache "$I" "$plan" 2>"$T/img.err"); [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && ok plan-as-exec-hook || bad plan-as-exec-hook "$o $(cat $T/img.err)"
  # the calls of leinlaunch, and another copy of the tool, which has other inodes and times
  "$I" check "$plan" "$T/cache" 2>"$T/img.err" && [ ! -s "$T/img.err" ] && ok plan-check || bad plan-check "$(cat $T/img.err)"
  mkdir -p "$T/copy"; for x in java patched clj bin build.sh; do cp -R "$HERE/../$x" "$T/copy/"; done
  "$T/copy/bin/clj-image" check "$plan" "$T/cache" 2>"$T/img.err" && ok plan-check-other-copy || bad plan-check-other-copy "$(cat $T/img.err)"
  sed "s|^\(cwd.*\)$|\1${tab}more|; s|^\(cp.*\)$|\1${tab}more|; s|^\(setenv.*\)$|\1${tab}more|; s|^\(init.*\)$|\1${tab}more|" "$plan" > "$T/fields.plan"
  o=$("$I" start "$T/fields.plan" "$T/cache" 2>"$T/img.err"); [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && [ ! -s "$T/img.err" ] && ok plan-extra-fields || bad plan-extra-fields "$o $(cat $T/img.err)"
  # one jar more: no image fits (with CLJ_IMAGE_PREDICT=1 a related one would be used, and said so)
  cp "$T/libs/mylib.jar" "$T/libs/extra.jar"; sed "s|^end|cp${tab}$T/libs/extra.jar\\
end|" "$plan" > "$T/more.plan"
  "$I" check "$T/more.plan" "$T/cache" 2>"$T/img.err" && bad plan-check-other-jars "exit 0" || { grep -q 'no image for this class path' "$T/img.err" && ok plan-check-other-jars || bad plan-check-other-jars "$(cat $T/img.err)"; }
  o=$("$I" start "$T/more.plan" "$T/cache" 2>"$T/img.err"); [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && grep -q 'loading from source' "$T/img.err" && ok plan-other-jars-says-so || bad plan-other-jars-says-so "$o $(cat $T/img.err)"
  # format 2 (more line kinds, to be ignored) uses the image; an unknown format starts without it, and never stops
  for v in 2 9; do
    { echo "leinlaunch-plan${tab}$v"; echo "root${tab}$d"; echo "relkey${tab}k"; echo "jdk${tab}27"; echo "pom${tab}/x/pom.properties${tab}a=b\\n"
      echo "stamp${tab}file${tab}/x${tab}1"; sed 1d "$plan"; } > "$T/y$v.plan"
    o=$(CLJ_IMAGE_CACHE=$T/cache "$I" "$T/y$v.plan" 2>"$T/img.err")
    [ "$o" = '42 "yes" "a\\b" true "m1-h1"' ] && [ "$(grep -c 'loading from source' "$T/img.err")" = $((v/9)) ] && ok plan-format-$v || bad plan-format-$v "$o $(cat $T/img.err)"
  done
  [ -z "$(ls "${TMPDIR:-/tmp}"/clj-image-init.* 2>/dev/null)" ] || note "note: init files left in ${TMPDIR:-/tmp} (lein's form deletes its own; this probe's form does not)"
  rm -f "${TMPDIR:-/tmp}"/clj-image-init.*
fi

# ---- a build while a process runs from the same cache; stale locks; collection
if wanted running; then
  export CLJ_IMAGE_CACHE=$T/cache3 CLJ_IMAGE_KEEP=1
  fresh running
  build "$d"
  old=$(ls -d "$T"/cache3/images/*/gen-*)
  cat > "$T/probe/wait.clj" <<EOF
(require 'app.top)
(spit "$T/started" "")
(while (not (.exists (java.io.File. "$T/go"))) (Thread/sleep 50))
(require 'clojure.pprint 'app.lazy 'nrepl.core)
(prn (app.fns/f 1) (app.proto/pm 2) app.lazy/z (count (ns-publics 'nrepl.core)))
EOF
  "$I" start --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" -- "$T/probe/wait.clj" > "$T/wait.out" 2> "$T/wait.err" & rp=$!
  n=0; while [ ! -f "$T/started" ] && [ $n -lt 300 ]; do sleep 0.1; n=$((n+1)); done
  # stale locks: dead owners
  mkdir "$T/cache3/slot-1" "$T/cache3/slot-2" "$T/cache3/slot-3" "$T/cache3/gc.lock"
  for l in slot-1 slot-2 slot-3 gc.lock; do echo 999999 > "$T/cache3/$l/pid"; done
  sub s/h1/h-r1/ "$d/src/app/helpers.clj"; build "$d"
  grep -q 'removing stale lock' "$T/build.log" && ok stale-locks-recovered || bad stale-locks-recovered "$(grep clj-image "$T/build.log")"
  sub s/h-r1/h-r2/ "$d/src/app/helpers.clj"; build "$d"
  [ -d "$old" ] && ok generation-in-use-kept || bad generation-in-use-kept "removed $old"
  : > "$T/go"; wait $rp
  [ "$(cat "$T/wait.out")" = '[:f1 1] [:long1 2] "z1" '"$(sed 's/.* //' "$T/wait.out")" ] && ok running-while-building || bad running-while-building "$(cat $T/wait.out $T/wait.err)"
  sub s/h-r2/h-r3/ "$d/src/app/helpers.clj"; build "$d"
  n=$(ls -d "$T"/cache3/images/*/gen-* | wc -l); n=$((n))
  [ ! -d "$old" ] && [ $n = 1 ] && ok old-generations-removed || bad old-generations-removed "$n generations, $(ls -d $T/cache3/images/*/*)"
  compare after-collection "$d" main image:0
  u=$(ls "$T/cache3/store/units" | wc -l); k=$(grep -c '^units' "$T"/cache3/images/*/gen-*/units); 
  [ $((u)) -le $((k)) ] && ok store-collected || bad store-collected "$((u)) units in the store, $((k)) referred to"
  # killing a build leaves no lock and no half image behind
  rm -rf "$T"/cache3/slot-*          # the stale ones made above
  "$I" build --project "$d" --cp "$CP" --preload "${PRELOAD:-nrepl.server}" > "$T/kill.log" 2>&1 & bp=$!
  sleep 2; kill $bp; wait $bp 2>/dev/null
  [ -z "$(ls -d "$T"/cache3/slot-* "$T"/cache3/gc.lock 2>/dev/null)" ] && ok killed-build-unlocks || bad killed-build-unlocks "$(ls $T/cache3)"
  compare after-killed-build "$d" main image:0
  export CLJ_IMAGE_CACHE=$T/cache CLJ_IMAGE_KEEP=20
fi

# ---- random graphs: image start and source start after random edits, with and without rebuilding
if wanted random; then
  r=0; seed=0; rf=$fail
  CLJCP=${JARS%%:*}; CLJCP=$(echo "$JARS" | tr : '\n' | grep -E '/(clojure|spec\.alpha|core\.specs\.alpha)-' | tr '\n' :)
  gen() { "$JAVA" -XX:TieredStopAtLevel=1 -cp "$CLJCP" clojure.main "$HERE/gen.clj" "$@" || bad "generator $*" failed; }
  echo '(require (quote r.top)) (prn (r.top/report))' > "$T/probe/random.clj"
  while [ $r -lt $ROUNDS ]; do
    seed=$((seed+1)); d=$T/w/random$seed
    mkdir -p "$d/src" "$d/dev"; echo '(ns user (:require [r.top]))' > "$d/src/user.clj"
    gen "$d" $seed 0
    build "$d" || break
    compare "random seed=$seed step=0" "$d" random image:0
    for step in 1 2 3 4 5 6; do
      [ $r -lt $ROUNDS ] || break
      gen "$d" $seed $step
      compare "random seed=$seed step=$step" "$d" random image
      r=$((r+1))
      if [ $step = 3 ]; then     # incremental build from the store
        build "$d" || break
        compare "random seed=$seed step=$step rebuilt" "$d" random image:0
      fi
    done
  done
  note "random: $r rounds, $((fail-rf)) failures"
fi

# ---- nothing in the cache may hold a project path (all entries are stored, not compressed)
if wanted paths; then
  # emb*: a project whose macros compute its own path; the JVM's cache may keep that string from the training run
  hits=$(grep -rlaF -e "$T/base" -e "$T/w/" -e "$T/wt" "$T/cache" 2>/dev/null | grep -v '/users/' |
         while read -r h; do case $h in (*/app.aot) grep -aoE "$T/(base|wt|w/)[a-z0-9]*" "$h" | grep -qv '/w/emb' || continue;; esac; echo "$h"; done)
  [ -z "$hits" ] && ok no-project-path-in-cache || bad no-project-path-in-cache "$hits"
  g=$(ls "$T"/cache/images/*/gen-*/image.jar | head -1)
  [ -z "$(unzip -v "$g" 2>/dev/null | grep Defl)" ] && ok image-jar-is-stored || bad image-jar-is-stored "compressed entries: grep above proves nothing"
fi

note "passed $pass, failed $fail"
[ $fail = 0 ]
