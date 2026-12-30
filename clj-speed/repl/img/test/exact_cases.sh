#!/bin/bash
# exact_cases.sh PATH/TO/clj-image [CASE ...] : invented projects on which a start from the image of "exact or prefix" could
# differ from a load from source. Every start is compared with a load from source of the same tree. Phases per case:
#   start0 (nothing edited), start1 (edit 1), built1 (rebuild in the same cache), start2 (edit 2), built2 (rebuild),
#   revert (first tree again, no rebuild), rebuilt3, wtstart (a second copy of the project with edit 1, using the
#   first one's images), wtbuilt (that copy builds in the same cache).
# Prints per case: NAME: phase=ok|STALE ... ; exit 1 if anything is stale. PHASES="start0 start1" limits the phases.
# bash 3.2 + BSD tools; clojure 1.12.7 in ~/.m2; javac and jar from JAVA_HOME. KEEP=1 keeps the work directory.
I=$1; [ -x "$I" ] || { echo "usage: $0 PATH/TO/clj-image [CASE ...]" >&2; exit 2; }; shift; ONLY=" $* "
I=$(cd "$(dirname "$I")" && pwd)/$(basename "$I")
if [ -z "$JAVA_HOME" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 27) && export JAVA_HOME; fi
M=${M2:-$HOME/.m2/repository}/org/clojure; JARS=$M/clojure/1.12.7/clojure-1.12.7.jar
for a in spec.alpha core.specs.alpha; do j=$(ls "$M/$a"/*/*.jar 2>/dev/null | grep -v sources | tail -1); [ -n "$j" ] || { echo "missing $a" >&2; exit 2; }; JARS=$JARS:$j; done
T=$(mktemp -d "${TMPDIR:-/tmp}/adv.XXXXXX") || exit 2; T=$(cd "$T" && pwd -P); [ -n "$KEEP" ] && echo "work: $T" || trap 'rm -rf "$T"' EXIT; fail=0
CP=src:res:$JARS

JB=${JAVA_HOME:+$JAVA_HOME/bin/}
CP=src:res:$JARS
ALL="start0 start1 built1 start2 built2 revert rebuilt3 wtstart wtbuilt"; PHASES=${PHASES:-$ALL}

new() { N=$1; D=$T/$N/p; mkdir -p "$D/src" "$D/res" "$D/data"; cd "$D" || exit 2; echo '(ns user (:require a b))' > src/user.clj; CASECP=$CP; }
f() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }
k=0; last=
# PART=1/3: every third case, from the second on (three such runs side by side do all of them)
wanted() { [ "$N" = "$last" ] || { last=$N; k=$((k+1)); }; [ -z "$PART" ] || [ $((k % ${PART#*/})) = "${PART%/*}" ] || return 1; [ "$ONLY" = "  " ] || case $ONLY in *" $N "*) ;; *) return 1;; esac; }
has() { case " $PHASES " in *" $1 "*) return 0;; esac; return 1; }
build() { ( [ -f env ] && . ./env; "$I" build --cache "$T/$N/cache" --cp "$CASECP" --preload "" > "$T/$N/build-$1.log" 2>&1 ) || { echo "$N: build failed ($1)"; tail -5 "$T/$N/build-$1.log"; fail=1; return 1; }; }
cmpr() {      # PHASE FORM
  has "$1" || return 0
  img=$( [ -f env ] && . ./env; "$I" start --cache "$T/$N/cache" --cp "$CASECP" --preload "" -- -e "$2" -e "(shutdown-agents)" 2> "$T/$N/start-$1.err" )
  src=$( [ -f env ] && . ./env; "${JB}java" -cp "$CASECP" clojure.main -e "(require 'user)" -e "$2" -e "(shutdown-agents)" 2> "$T/$N/source-$1.err" )
  [ -n "$src" ] || { echo "$N $1: NO OUTPUT from source"; head -5 "$T/$N/source-$1.err"; fail=1; return; }
  if [ "$img" = "$src" ]; then R="$R $1=ok"; else R="$R $1=STALE"; fail=1; echo "      $N $1  image: $img  source: $src  $(grep -h -m2 'changed file\|not used\|Exception\|Error' "$T/$N/start-$1.err" | head -2 | tr '\n' ' ' | cut -c1-240)"; fi
}
# run FORM EDIT1 [EDIT2] : edits are shell commands run in the project directory
run() {
  wanted || return 0
  R=; cp -Rp . "$T/$N/first"; e2=${3:-'echo ";; again" >> src/user.clj'}
  build 0 || return
  cmpr start0 "$1"
  sh -c "$2"; cmpr start1 "$1"
  if has built1 || has start2 || has built2; then build 1 || return; cmpr built1 "$1"; fi
  sh -c "$e2"; cmpr start2 "$1"
  if has built2; then build 2 || return; cmpr built2 "$1"; fi
  rm -rf src res data env; cp -R "$T/$N/first/." .; cmpr revert "$1"
  if has rebuilt3; then build 3 || return; cmpr rebuilt3 "$1"; fi
  if has wtstart || has wtbuilt; then
    mkdir -p "$T/$N/other"; cp -R "$T/$N/first/." "$T/$N/other/"; cd "$T/$N/other" || return; sh -c "$2"; cmpr wtstart "$1"
    if has wtbuilt; then build 4 || return; cmpr wtbuilt "$1"; fi
  fi
  echo "$N:$R"
  cd "$T" && [ -n "$KEEP" ] || rm -rf "$T/$N"
}

# ---------------------------------------------------------------- state that only expansion makes
new expand_counter     # a macro numbers its uses; after an edit a file from source continues from the image's zero
f src/m.clj '(ns m) (def n (atom 0)) (defmacro id [] (swap! n inc))'
f src/a.clj '(ns a (:require m)) (def x [(m/id) (m/id)])'
f src/b.clj '(ns b (:require m)) (def y (m/id))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj' 'echo "(def w (m/id))" >> src/b.clj'

new expand_once        # a macro defines its helper only the first time it is expanded anywhere
f src/m.clj '(ns m) (def seen (atom #{})) (defmacro once [k] (if (@seen k) :again (do (swap! seen conj k) :first)))'
f src/a.clj '(ns a (:require m)) (def x (m/once :k))'
f src/b.clj '(ns b (:require m)) (def y (m/once :k))'
run '(prn a/x b/y)' 'echo ";; touched" >> src/b.clj'

new expand_volatile    # the same through a java collection, which no Clojure reference sees
f src/m.clj '(ns m) (def seen (java.util.ArrayList.)) (defmacro note [k] (.add seen k) (count seen))'
f src/a.clj '(ns a (:require m)) (def x (m/note 1))'
f src/b.clj '(ns b (:require m)) (def y (m/note 2))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_intern      # a macro interns a var into a third namespace while expanding; a later file looks for it
f src/m.clj '(ns m) (create-ns (quote bag)) (defmacro put [s v] (intern (quote bag) s v) nil)'
f src/a.clj '(ns a (:require m)) (m/put k 1)'
f src/b.clj '(ns b (:require a)) (def y (some-> (ns-resolve (quote bag) (quote k)) deref))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_multi       # a macro adds a method while expanding
f src/m.clj '(ns m) (defmulti h identity) (defmethod h :default [_] :none) (defmacro reg [k] (.addMethod h k (fn [_] :some)) nil)'
f src/a.clj '(ns a (:require m)) (m/reg :k)'
f src/b.clj '(ns b (:require m a)) (def y (m/h :k))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_alias       # a macro adds an alias or refer to the namespace; the edited unit after relies on state it set
f src/m.clj '(ns m) (def flag (atom :no)) (defmacro set-flag [] (reset! flag :yes) nil)'
f src/a.clj '(ns a (:require m)) (m/set-flag)'
f src/b.clj '(ns b (:require m a)) (def y (deref m/flag))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new gensym_kept        # a macro in an image file and one in a source file must not make the same name
f src/m.clj '(ns m) (defmacro k [] (keyword (name (gensym "k"))))'
f src/a.clj '(ns a (:require m)) (def x (m/k))'
f src/b.clj '(ns b (:require m a)) (def y (m/k))'
run '(prn (= a/x b/y))' 'echo "(def z 1)" >> src/b.clj' 'echo "(def w (m/k))" >> src/b.clj'

# ---------------------------------------------------------------- inputs: ways of reading that a hook can miss
reader() {      # NAME FORM-THAT-READS : macro in a, b after it; the file is edited
  new "$1"; f res/r.txt old; f data/r.txt old
  f src/a.clj "(ns a (:require [clojure.java.io :as io])) (defmacro v [] $2) (def x (v))"
  f src/b.clj '(ns b (:require a)) (def y (a/v))'
}
reader path_slurp '(slurp "data/r.txt")';                               run '(prn a/x b/y)' 'echo new > data/r.txt' 'echo newer > data/r.txt'
reader path_stream '(with-open [i (java.io.FileInputStream. "data/r.txt")] (String. (.readAllBytes i)))'; run '(prn a/x b/y)' 'echo new > data/r.txt'
reader path_nio '(java.nio.file.Files/readString (java.nio.file.Path/of "data/r.txt" (make-array String 0)))'; run '(prn a/x b/y)' 'echo new > data/r.txt'
reader path_random '(with-open [i (java.io.RandomAccessFile. "data/r.txt" "r")] (.readLine i))'; run '(prn a/x b/y)' 'echo new > data/r.txt'
reader path_channel '(with-open [c (java.nio.channels.FileChannel/open (.toPath (io/file "data/r.txt")) (make-array java.nio.file.OpenOption 0))] (let [b (java.nio.ByteBuffer/allocate 8)] (.read c b) (String. (.array b) 0 3)))'; run '(prn a/x b/y)' 'echo new > data/r.txt'
reader res_system '(with-open [i (.getResourceAsStream (ClassLoader/getSystemClassLoader) "r.txt")] (String. (.readAllBytes i)))'; run '(prn a/x b/y)' 'echo new > res/r.txt'
reader res_base '(slurp (.getResource (clojure.lang.RT/baseLoader) "r.txt"))'; run '(prn a/x b/y)' 'echo new > res/r.txt'
reader res_all '(mapv slurp (enumeration-seq (.getResources (.getContextClassLoader (Thread/currentThread)) "r.txt")))'; run '(prn a/x b/y)' 'echo new > res/r.txt' 'echo two > src/r.txt'
reader file_exists '(.exists (io/file "data/flag"))';                   run '(prn a/x b/y)' 'touch data/flag' 'rm data/flag'
reader file_length '(.length (io/file "data/r.txt"))';                  run '(prn a/x b/y)' 'echo longer-text > data/r.txt'
reader file_mtime '(quot (.lastModified (io/file "data/r.txt")) 1000)'; run '(prn a/x b/y)' 'touch -t 200001010000 data/r.txt'
reader dir_list '(vec (sort (.list (io/file "data"))))';                run '(prn a/x b/y)' 'echo n > data/n.txt' 'rm data/r.txt'
reader dir_seq '(count (file-seq (io/file "src")))';                    run '(prn a/x b/y)' 'echo ";" > src/zz.clj'
reader dir_glob '(with-open [s (java.nio.file.Files/list (.toPath (io/file "data")))] (.count s))'; run '(prn a/x b/y)' 'echo n > data/n.txt'
reader sh_read '(do (require (quote clojure.java.shell)) (:out ((resolve (quote clojure.java.shell/sh)) "cat" "data/r.txt")))'; run '(prn a/x b/y)' 'echo new > data/r.txt'
reader env_one '(System/getenv "ADV_X")';                               run '(prn a/x b/y)' 'echo "export ADV_X=1" > env' 'echo "export ADV_X=2" > env'
reader env_all '(get (into {} (System/getenv)) "ADV_Y")';               run '(prn a/x b/y)' 'echo "export ADV_Y=1" > env'
reader env_has '(.containsKey (System/getenv) "ADV_Z")';                run '(prn a/x b/y)' 'echo "export ADV_Z=1" > env'
reader prop_read '(System/getProperty "adv.p")';                        run '(prn a/x b/y)' 'echo "export JDK_JAVA_OPTIONS=-Dadv.p=1" > env'
reader user_dir_file '(slurp (io/file (System/getProperty "user.dir") "data" "r.txt"))'; run '(prn a/x b/y)' 'echo new > data/r.txt'

# ---------------------------------------------------------------- resources and sources that appear, vanish, or are both
reader res_appears '(if-let [u (io/resource "late.txt")] (slurp u) :none)'; run '(prn a/x b/y)' 'echo here > res/late.txt' 'rm res/late.txt'
reader res_vanishes '(if-let [u (io/resource "r.txt")] (slurp u) :none)';   run '(prn a/x b/y)' 'rm res/r.txt'
reader res_shadow '(slurp (io/resource "r.txt"))';                          run '(prn a/x b/y)' 'echo shadow > src/r.txt'

new clj_as_data        # a source file read as a resource by a file that loads before it
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro text [] (count (slurp (io/resource "c.clj")))) (def x (text))'
f src/c.clj '(ns c) (def v 1)'; f src/b.clj '(ns b (:require c)) (def y c/v)'
run '(prn a/x b/y)' 'echo "(def w 2)" >> src/c.clj'

new optional_appears   # a library that is looked for and not there
f src/a.clj '(ns a) (def x (try (require (quote opt)) :there (catch java.io.FileNotFoundException _ :missing)))'
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "(ns opt)" > src/opt.clj' 'rm src/opt.clj'

new clj_beats_cljc     # a new .clj takes precedence over the .cljc that was compiled
f src/a.clj '(ns a (:require c)) (defmacro v [] c/v) (def x (v))'
f src/c.cljc '(ns c) (def v :cljc)'; f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo "(ns c) (def v :clj)" > src/c.clj' 'rm src/c.clj'

new data_reader        # the reader function of a tag changes
f res/data_readers.clj '{adv/t r/read-t}'; f src/r.clj '(ns r) (defn read-t [x] [:one x])'
f src/a.clj '(ns a (:require r)) (def x #adv/t 1)'; f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "(ns r) (defn read-t [x] [:two x])" > src/r.clj'

# ---------------------------------------------------------------- order, parts, reload, cycles
new parts              # an in-ns part changes after the file that loads it has defined something from state
f src/a.clj '(ns a) (load "a_part") (def x (pv))'; f src/a_part.clj '(in-ns (quote a)) (defmacro pm [] :one) (defn pv [] (pm))'
f src/b.clj '(ns b (:require a)) (def y (a/pm))'
run '(prn a/x b/y)' 'echo "(in-ns (quote a)) (defmacro pm [] :two) (defn pv [] (pm))" > src/a_part.clj'

new load_of_ns         # load of a file that has its own ns, in the middle of another
f src/a.clj '(ns a) (def before 1) (load "/c") (def x (c/m))'; f src/c.clj '(ns c) (defmacro m [] :one)'
f src/b.clj '(ns b (:require c)) (def y (c/m))'
run '(prn a/x b/y)' 'echo "(ns c) (defmacro m [] :two)" > src/c.clj'

new require_mid        # a file that began before the edited one and ends after it
f src/a.clj '(ns a) (def st (atom [])) (swap! st conj :a1) (require (quote c)) (swap! st conj :a2) (def x (deref st))'
f src/c.clj '(ns c) (swap! a/st conj :c)'; f src/b.clj '(ns b (:require a)) (def y (count a/x))'
run '(prn a/x b/y)' 'echo "(swap! a/st conj :c2)" >> src/c.clj'

new reload_twice       # a unit loaded a second time reads an input that its first load did not
f res/r.txt old
f src/flag.clj '(ns flag) (defonce n (atom 0))'
f src/c.clj '(ns c (:require flag [clojure.java.io :as io])) (swap! flag/n inc) (defmacro v [] (if (< 1 (deref flag/n)) (slurp (io/resource "r.txt")) :first)) (def x (v))'
f src/a.clj '(ns a (:require c))'
f src/b.clj '(ns b (:require a)) (require (quote c) :reload) (def y c/x)'
run '(prn b/y)' 'echo new > res/r.txt'

new reload_state       # :reload of an earlier unit after a changed one
f src/c.clj '(ns c) (defmacro m [] :one)'
f src/a.clj '(ns a (:require c)) (defmacro v [] (c/m)) (def x (v))'
f src/b.clj '(ns b (:require a)) (require (quote a) :reload) (def y a/x)'
run '(prn a/x b/y)' 'echo "(ns c) (defmacro m [] :two)" > src/c.clj'

new cycle_load         # two files that load each other in part
f src/a.clj '(ns a) (declare from-c) (load "/c") (def x (from-c))'
f src/c.clj '(in-ns (quote a)) (defmacro cm [] :one) (defn from-c [] (cm))'
f src/b.clj '(ns b (:require a)) (def y (a/cm))'
run '(prn a/x b/y)' 'echo "(in-ns (quote a)) (defmacro cm [] :two) (defn from-c [] (cm))" > src/c.clj'

# ---------------------------------------------------------------- reads at other times
new thread_reads       # a thread started while loading reads the input later
f res/r.txt old
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (def fut (future (Thread/sleep 300) (slurp (io/resource "r.txt")))) (defmacro v [] (deref fut))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn (deref a/fut) b/y)' 'echo new > res/r.txt'

new thread_early       # a thread reads it before the file that started it is finished, and the value stays in a promise
f res/r.txt old
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (def p (promise)) (.start (Thread. (fn [] (deliver p (slurp (io/resource "r.txt")))))) (deref p)'
f src/b.clj '(ns b (:require a)) (defmacro v [] (deref a/p)) (def y (v))'
run '(prn b/y)' 'echo new > res/r.txt'

new delay_forced       # read through a delay by an expansion
f res/r.txt old
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (def d (delay (slurp (io/resource "r.txt")))) (defmacro v [] (deref d)) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo new > res/r.txt'

new registry_later     # a registry read by a macro, a registration added by the edit to a file loaded before the reader
printf '%s\n' '(ns user (:require d b))' > src/user.clj
f src/r.clj '(ns r) (def reg (atom #{})) (defmacro known [] (vec (sort (deref reg))))'
f src/d.clj '(ns d (:require r))'; f src/b.clj '(ns b (:require r)) (def y (r/known))'
run '(prn b/y)' 'echo "(swap! r/reg conj :new)" >> src/d.clj' 'echo "(swap! r/reg conj :two)" >> src/d.clj'

new names_appear       # refer of all names by a macro, and a name added
f src/c.clj '(ns c) (defn one [] 1)'
f src/m.clj '(ns m) (defmacro all-of [n] (list (quote clojure.core/refer) (list (quote quote) n)))'
f src/a.clj '(ns a (:require m c))'
f src/b.clj '(ns b (:require m c a)) (m/all-of c) (defmacro has [] (boolean (ns-resolve (quote b) (quote two)))) (def y (has))'
run '(prn b/y)' 'echo "(defn two [] 2)" >> src/c.clj'

new user_changes       # user.clj itself: state made before its requires
printf '%s\n' '(def st (atom :one))' '(ns user (:require a b))' > src/user.clj
f src/a.clj '(ns a) (defmacro v [] (deref (deref (resolve (quote user/st))))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'printf "%s\n" "(def st (atom :two))" "(ns user (:require a b))" > src/user.clj'

# ---------------------------------------------------------------- expansion-time effects that could go unnoticed
new intern_here        # a macro interns a var, with its value, into the namespace that it expands in
f src/m.clj '(ns m) (defmacro defhelper [n v] (intern *ns* n v) nil)'
f src/a.clj '(ns a (:require m)) (m/defhelper helper 42)'
f src/b.clj '(ns b (:require a)) (def y (some-> (resolve (quote a/helper)) deref str))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new eval_def_here      # a macro defines its helper with eval, then expands to a name only
f src/m.clj '(ns m) (defmacro defhelper [] (eval (quote (def helper 42))) nil)'
f src/a.clj '(ns a (:require m)) (m/defhelper)'
f src/b.clj '(ns b (:require a)) (def y (some-> (resolve (quote a/helper)) deref str))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new eval_type_here     # a macro makes a type with eval and keeps only its name
f src/m.clj '(ns m) (defmacro mk [] (eval (quote (deftype Made []))) nil)'
f src/a.clj '(ns a (:require m)) (m/mk)'
f src/b.clj '(ns b (:require a)) (def y (boolean (try (Class/forName "a.Made" false (clojure.lang.RT/baseLoader)) (catch ClassNotFoundException _ nil))))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_future      # the state is changed on another thread while the macro waits
f src/m.clj '(ns m) (def n (atom 0)) (defmacro id [] @(future (swap! n inc)))'
f src/a.clj '(ns a (:require m)) (def x (m/id))'
f src/b.clj '(ns b (:require m)) (def y (m/id))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_thread_reg  # a thread started and joined by a macro registers
f src/m.clj '(ns m) (def reg (atom [])) (defmacro note [k] (doto (Thread. (bound-fn [] (swap! reg conj k))) .start .join) nil)'
f src/a.clj '(ns a (:require m)) (m/note :a)'
f src/b.clj '(ns b (:require m a)) (def y (deref m/reg))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_javamap     # a registry in a java.util map, filled by one expansion and read by another file
f src/m.clj '(ns m) (def reg (java.util.HashMap.)) (defmacro put [k v] (.put reg k v) nil) (defmacro has [k] (boolean (get reg k)))'
f src/a.clj '(ns a (:require m)) (m/put :k 1)'
f src/b.clj '(ns b (:require m a)) (def y (m/has :k))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_field       # the same with a mutable field of a deftype
f src/m.clj '(ns m) (definterface IBox (put [x]) (get [])) (deftype Box [^:unsynchronized-mutable v] IBox (put [_ x] (set! v x)) (get [_] v)) (def box (Box. 0)) (defmacro fill [] (.put box 1) nil)'
f src/a.clj '(ns a (:require m)) (m/fill)'
f src/b.clj '(ns b (:require m a)) (def y (.get ^m.IBox m/box))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_sysprop     # the same with a system property
f src/m.clj '(ns m) (defmacro fill [] (System/setProperty "adv.q" "3") nil)'
f src/a.clj '(ns a (:require m)) (m/fill)'
f src/b.clj '(ns b (:require a)) (def y (System/getProperty "adv.q"))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_delay       # a delay that only an expansion forces
f src/m.clj '(ns m) (def d (delay :v)) (defmacro use-it [] (deref d) nil)'
f src/a.clj '(ns a (:require m)) (m/use-it)'
f src/b.clj '(ns b (:require m a)) (def y (realized? m/d))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_agent       # a macro sends to an agent and waits
f src/m.clj '(ns m) (def g (agent 0)) (defmacro tick [] (send g inc) (await g) nil)'
f src/a.clj '(ns a (:require m)) (m/tick)'
f src/b.clj '(ns b (:require m a)) (def y (deref m/g))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_watch       # a macro adds a watch or a validator, which is not a change of the value
f src/m.clj '(ns m) (def a (atom 0)) (def log (atom [])) (defmacro hook [] (add-watch a :w (fn [_ _ _ v] (swap! log conj v))) nil)'
f src/a.clj '(ns a (:require m)) (m/hook)'
f src/b.clj '(ns b (:require m a)) (swap! m/a inc) (def y (deref m/log))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new inline_state       # an :inline function counts its uses
f src/m.clj '(ns m) (def n (atom 0)) (defn id {:inline (fn [_] (swap! n inc))} [_] :called)'
f src/a.clj '(ns a (:require m)) (def x (m/id 0))'
f src/b.clj '(ns b (:require m a)) (def y (m/id 0))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj' 'echo "(def w (m/id 0))" >> src/b.clj'

new reader_fn_state    # a data reader function counts its uses
f res/data_readers.clj '{adv/n r/read-n}'; f src/r.clj '(ns r) (def n (atom 0)) (defn read-n [_] (swap! n inc))'
f src/a.clj '(ns a (:require r)) (def x #adv/n 0)'
f src/b.clj '(ns b (:require r a)) (def y #adv/n 0)'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj' 'echo "(def w #adv/n 0)" >> src/b.clj'

new read_eval_state    # the same with #=
f src/r.clj '(ns r) (def n (atom 0))'
f src/a.clj '(ns a (:require r)) (def x #=(clojure.core/eval (swap! r/n inc)))'
f src/b.clj '(ns b (:require r a)) (def y (deref r/n))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj'

new memo_expand        # an expansion through memoize
f src/m.clj '(ns m) (def n (atom 0)) (def next-id (memoize (fn [k] (swap! n inc)))) (defmacro id [k] (next-id k))'
f src/a.clj '(ns a (:require m)) (def x (m/id :a))'
f src/b.clj '(ns b (:require m a)) (def y (m/id :b))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj'

new require_in_macro   # an expansion loads a lib with an alias, a refer and a method
f src/l.clj '(ns l) (def v 1) (def w 2) (defmulti h identity) (defmethod h :k [_] :l)'
f src/m.clj '(ns m) (defmacro need [] (require (quote [l :as el :refer [w]])) nil)'
f src/a.clj '(ns a (:require m)) (m/need)'
f src/b.clj '(ns b (:require a)) (def y [(some-> (find-ns (quote a)) ns-aliases keys vec) (some-> (ns-resolve (quote a) (quote w)) deref)])'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

# ---------------------------------------------------------------- the ns form and what precedes its end
new ns_tail            # only the text after the ns form changes; what the ns form loads depends on the file
f src/d.clj '(ns d (:require [clojure.java.io :as io])) (defmacro size [] (count (slurp (io/resource "a.clj")))) (def n (size))'
f src/a.clj '(ns a (:require d)) (def x d/n)'
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn d/n a/x b/y)' 'echo "(def z 1)" >> src/a.clj' 'echo "(def w 2)" >> src/a.clj'

new ns_source_fn       # the same through clojure.repl/source-fn
f src/d.clj '(ns d (:require clojure.repl)) (def a1 1) (defmacro src [] (clojure.repl/source-fn (quote d/a1))) (def s (src))'
f src/a.clj '(ns a (:require d)) (defn g [] 1) (defmacro gs [] (clojure.repl/source-fn (quote a/g))) (def x (gs))'
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "(ns a (:require d)) (defn g [] 2) (defmacro gs [] (clojure.repl/source-fn (quote a/g))) (def x (gs))" > src/a.clj'

new ns_docstring       # the change is inside the ns form, after characters of several bytes
f src/a.clj '(ns a "éééééééé one") (defmacro doc-of [] (:doc (meta *ns*))) (def x (doc-of))'
f src/b.clj '(ns b (:require a)) (def y (a/doc-of))'
run '(prn a/x b/y)' 'echo "(ns a \"éééééééé two\") (defmacro doc-of [] (:doc (meta *ns*))) (def x (doc-of))" > src/a.clj'

new ns_requires        # the ns form changes and the rest of the file does not
f src/c.clj '(ns c) (def v :c)'; f src/d.clj '(ns d) (def v :d)'
f src/a.clj '(ns a (:require [c :as k])) (def x k/v)'
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "(ns a (:require [d :as k])) (def x k/v)" > src/a.clj'

new set_before_ns      # a form before ns changes
f src/a.clj '(set! *unchecked-math* false) (ns a) (def x (try (+ Long/MAX_VALUE (long (count []))  1) (catch ArithmeticException _ :overflow)))'
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "(set! *unchecked-math* true) (ns a) (def x (try (+ Long/MAX_VALUE (long (count []))  1) (catch ArithmeticException _ :overflow)))" > src/a.clj'

new crlf               # windows line ends, edit after the ns form
printf '(ns a (:require [clojure.java.io :as io]))\r\n(def x 1)\r\n' > src/a.clj
f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'printf "(def z 2)\r\n" >> src/a.clj'

# ---------------------------------------------------------------- things that appear
new dir_appears        # a resource directory that is looked for and not there
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro v [] (boolean (io/resource "extra"))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'mkdir res/extra && echo 1 > res/extra/one' 

new dot_name           # a resource asked for with ./ and not there
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro v [] (boolean (io/resource "./late.txt"))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo here > res/late.txt'

new second_copy        # getResources: a copy further down the class path changes
f src/r.txt first; f res/r.txt old
f src/a.clj '(ns a) (defmacro v [] (mapv slurp (enumeration-seq (.getResources (clojure.lang.RT/baseLoader) "r.txt")))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo new > res/r.txt'

new second_copy_appears
f src/r.txt first
f src/a.clj '(ns a) (defmacro v [] (count (enumeration-seq (.getResources (clojure.lang.RT/baseLoader) "r.txt")))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo new > res/r.txt'

new second_readers     # data_readers.clj in two directories; the second one changes
f src/data_readers.clj '{adv/one r/one}'; f res/data_readers.clj '{adv/t r/one}'
f src/r.clj '(ns r) (defn one [x] [:one x]) (defn two [x] [:two x])'
f src/a.clj '(ns a (:require r)) (def x #adv/t 1)'; f src/b.clj '(ns b (:require a)) (def y a/x)'
run '(prn a/x b/y)' 'echo "{adv/t r/two}" > res/data_readers.clj'

new class_appears      # a class file in a project directory that was looked for and not there
mkdir -p "$T/jv/x"; printf 'package x; public class Opt {}\n' > "$T/jv/x/Opt.java"; [ -f "$T/jv/x/Opt.class" ] || "${JB}javac" "$T/jv/x/Opt.java"
cp "$T/jv/x/Opt.class" data/Opt.bin
f src/a.clj '(ns a) (defmacro v [] (try (clojure.lang.RT/classForName "x.Opt") true (catch ClassNotFoundException _ false))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'mkdir -p res/x && cp data/Opt.bin res/x/Opt.class'

# ---------------------------------------------------------------- caches shared by two copies of a project
new url_in_code        # an expansion keeps a resource URL: each copy of the project has its own
f res/r.txt old
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro v [] (str (io/resource "r.txt"))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y 1)'
run '(prn (= a/x (str (clojure.java.io/resource "r.txt"))) b/y)' 'echo "(def z 1)" >> src/b.clj'

new url_in_code_space  # the same when the path needs escaping in a URL (the project directory has a space)
if wanted; then
  mv "$T/$N/p" "$T/$N/my p"; cd "$T/$N/my p" || exit 2
  f res/r.txt old
  f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro v [] (str (io/resource "r.txt"))) (def x (v))'
  f src/b.clj '(ns b (:require a)) (def y 1)'
  run '(prn (= a/x (str (clojure.java.io/resource "r.txt"))) b/y)' 'echo "(def z 1)" >> src/b.clj'
fi

# ---------------------------------------------------------------- a library jar with its own AOT classes
new stock_jar
if wanted; then
  S=$T/$N/lib; mkdir -p "$S/src/lib" "$S/out"
  f "$S/src/lib/s.clj" '(ns lib.s) (def n (atom 0)) (defmacro id [] (swap! n inc)) (def mine (id))'
  "${JB}java" -cp "$S/src:$S/out:$JARS" -Dclojure.compile.path="$S/out" -e 2>/dev/null; "${JB}java" -cp "$S/src:$S/out:$JARS" -Dclojure.compile.path="$S/out" clojure.main -e "(compile 'lib.s)" > /dev/null || echo "$N: cannot compile the library"
  mkdir -p "$S/out/lib"; cp -p "$S/src/lib/s.clj" "$S/out/lib/"; touch -t 200001010000 "$S/out/lib/s.clj"; ( cd "$S/out" && "${JB}jar" cf "$S/lib.jar" . )
  CASECP=$CP:$S/lib.jar
  f src/a.clj '(ns a (:require lib.s)) (def x (lib.s/id))'
  f src/b.clj '(ns b (:require lib.s a)) (def y (lib.s/id))'
  run '(prn lib.s/mine a/x b/y)' 'echo "(def z 1)" >> src/b.clj'
fi

new dir_listing        # a resource directory that exists is listed by an expansion
f res/kit/one 1
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (defmacro v [] (count (.list (io/file (.toURI (io/resource "kit")))))) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo 2 > res/kit/two'

new compile_flag       # an expansion looks at *compile-files*, true while the image is built
f src/a.clj '(ns a) (defmacro v [] (boolean *compile-files*)) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn a/x b/y)' 'echo "(def z 1)" >> src/b.clj'

new quoted_values      # an expansion quotes values that a class file cannot keep as they are
f src/a.clj '(ns a) (defmacro v [] (list (quote quote) [(sorted-map 2 :b 1 :a) (sorted-set 3 1 2) (clojure.lang.PersistentQueue/EMPTY)])) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y (a/v))'
run '(prn (mapv (comp str class) a/x) (mapv (comp str class) b/y))' 'echo "(def z 1)" >> src/b.clj'

new meta_read          # a file from source reads metadata of vars and of a namespace that came from the image
f src/a.clj '(ns ^{:k [1 2]} a "doc") (def ^{:k (inc 1) :l [(quote s)]} x 1) (defn ^String g ([^long n] (str n)))'
f src/b.clj '(ns b (:require a)) (def y [(meta (find-ns (quote a))) (dissoc (meta (var a/x)) :ns) (dissoc (meta (var a/g)) :ns)])'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

# ---------------------------------------------------------------- a stateful file is loaded from source, its dependents are not
new alone_gensym       # the stateful file makes a generated name, a later file compiled its value into itself
f src/m.clj '(ns m) (def n (atom 0)) (defmacro k [] (swap! n inc) (keyword (name (gensym "k"))))'
f src/a.clj '(ns a (:require m)) (def x (m/k))'
f src/b.clj '(ns b (:require a)) (defmacro v [] a/x) (def y (v))'
run '(prn (= a/x b/y))' 'echo "(def z 1)" >> src/b.clj' 'echo "(def w 2)" >> src/user.clj'

new alone_uuid         # the same with any value that is not the same twice
f src/m.clj '(ns m) (def n (atom 0)) (defmacro k [] (swap! n inc) (str (java.util.UUID/randomUUID)))'
f src/a.clj '(ns a (:require m)) (def x (m/k))'
f src/b.clj '(ns b (:require a)) (defmacro v [] a/x) (def y (v))'
run '(prn (= a/x b/y))' 'echo "(def z 1)" >> src/b.clj'

new alone_types        # types, protocols and interfaces of a stateful file, used by files from the image
f src/m.clj '(ns m) (def n (atom 0)) (defmacro id [] (swap! n inc))'
f src/a.clj '(ns a (:require m)) (def x (m/id)) (defprotocol P (p [_])) (defrecord R [f] P (p [_] f)) (deftype T [g]) (definterface I (i [])) (defn mk [] [(->R 1) (->T 2) (reify I (i [_] 3))])'
f src/b.clj '(ns b (:require a) (:import (a R T I))) (extend-protocol a/P T (p [t] (.g t))) (def y (let [[r t i] (a/mk)] [(a/p r) (a/p t) (.i ^I i) (instance? R r) (instance? T t) (instance? R (R. 9)) (satisfies? a/P (a/->R 0))]))'
run '(prn b/y (a/p (second (a/mk))) (instance? a.R (first (a/mk))))' 'echo "(def z 1)" >> src/b.clj'

new alone_record_const # a record literal of a stateful file in a later file
f src/m.clj '(ns m) (def n (atom 0)) (defmacro id [] (swap! n inc))'
f src/a.clj '(ns a (:require m)) (def x (m/id)) (defrecord R [f])'
f src/b.clj '(ns b (:require a)) (def y #a.R[1])'
run '(prn (= b/y (a/->R 1)) (instance? a.R b/y))' 'echo "(def z 1)" >> src/b.clj'

# ---------------------------------------------------------------- changes to java objects that are not collections
new expand_array
f src/m.clj '(ns m) (def a (long-array 1)) (defmacro put [] (aset a 0 7) nil)'
f src/a.clj '(ns a (:require m)) (m/put)'
f src/b.clj '(ns b (:require m a)) (def y (aget ^longs m/a 0))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_builder
f src/m.clj '(ns m) (def sb (StringBuilder.)) (def w (java.io.StringWriter.)) (defmacro put [] (.append sb "x") (.write w "y") nil)'
f src/a.clj '(ns a (:require m)) (m/put)'
f src/b.clj '(ns b (:require m a)) (def y [(str m/sb) (str m/w)])'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_java_field
f src/m.clj '(ns m) (def pt (java.awt.Point. 0 0)) (defmacro put [] (set! (.x ^java.awt.Point pt) 3) nil)'
f src/a.clj '(ns a (:require m)) (m/put)'
f src/b.clj '(ns b (:require m a)) (def y (.x ^java.awt.Point m/pt))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_transient
f src/m.clj '(ns m) (def t (transient #{})) (defmacro put [] (conj! t :k) nil)'
f src/a.clj '(ns a (:require m)) (m/put)'
f src/b.clj '(ns b (:require m a)) (def y (count m/t))'
run '(prn b/y)' 'echo "(def z 1)" >> src/b.clj'

new expand_write       # an expansion writes a file that is read later; a clean checkout does not have it
f src/a.clj '(ns a) (defmacro v [] (spit "data/gen.txt" "made") 1) (def x (v))'
f src/b.clj '(ns b (:require a)) (def y 1)'
run '(prn (.exists (java.io.File. "data/gen.txt")))' 'rm -f data/gen.txt'

# ---------------------------------------------------------------- reads that the agent may not see
reader rw_channel '(with-open [c (java.nio.channels.FileChannel/open (.toPath (io/file "data/r.txt")) (into-array java.nio.file.OpenOption [java.nio.file.StandardOpenOption/READ java.nio.file.StandardOpenOption/WRITE]))] (let [b (java.nio.ByteBuffer/allocate 3)] (.read c b) (String. (.array b))))'
run '(prn a/x b/y)' 'echo new > data/r.txt'
reader nio_mtime '(.toMillis (java.nio.file.Files/getLastModifiedTime (.toPath (io/file "data/r.txt")) (make-array java.nio.file.LinkOption 0)))'
run '(prn a/x b/y)' 'touch -t 200001010000 data/r.txt'
reader can_execute '(.canExecute (io/file "data/r.txt"))'
run '(prn a/x b/y)' 'chmod +x data/r.txt'
reader env_builder '(get (.environment (ProcessBuilder. (java.util.ArrayList.))) "ADV_P")'
run '(prn a/x b/y)' 'echo "export ADV_P=1" > env'
reader time_zone '(.getID (java.util.TimeZone/getDefault))'
run '(prn a/x b/y)' 'echo "export TZ=Asia/Tokyo" > env'
reader clock_millis '(System/currentTimeMillis)'
run '(prn (< (- (System/currentTimeMillis) b/y) 1500))' 'sleep 2; echo ";; x" >> src/user.clj'
reader clock_instant '(.toEpochMilli (java.time.Instant/now))'
run '(prn (< (- (System/currentTimeMillis) b/y) 1500))' 'sleep 2; echo ";; x" >> src/user.clj'

new reload_type        # a file is loaded a second time by the build and makes its record again
f src/a.clj '(ns a) (defrecord R [f])'
f src/c.clj '(ns c (:require a)) (def before (a/->R 1))'
f src/b.clj '(ns b (:require a c)) (require (quote a) :reload) (def after (a/->R 2))'
f src/user.clj '(ns user (:require a c b d))'
f src/d.clj '(ns d (:require a b c) (:import (a R))) (def y [(instance? R c/before) (instance? R b/after) (= (class c/before) (class b/after))])'
run '(prn d/y)' 'echo "(def z 1)" >> src/d.clj' 'echo "(def w 2)" >> src/b.clj'

# ---------------------------------------------------------------- the build changes what a start then checks
unchanged() {  # FORM : nothing is edited. The first image may be outdated by what the build itself wrote ("again": right, but from source);
               # a second build has to cure that. The value is compared with a load from source each time.
  wanted || return 0
  R=
  for u in first second; do
    build $u || return
    out=$("$I" start --cache "$T/$N/cache" --cp "$CASECP" --preload "" -- -e "$1" -e "(shutdown-agents)" 2> "$T/$N/u.err")
    src=$("${JB}java" -cp "$CASECP" clojure.main -e "(require 'user)" -e "$1" -e "(shutdown-agents)" 2> /dev/null)
    if [ -z "$src" ] || [ "$out" != "$src" ]; then R="$R $u=STALE"; fail=1; echo "      $N $u  image: $out  source: $src"
    elif ! grep -q 'changed file\|not used' "$T/$N/u.err"; then R="$R $u=ok"
    elif [ $u = first ]; then R="$R first=again"
    else R="$R second=SEEN-AS-CHANGED"; fail=1; echo "      $N  $(grep -m1 'changed file\|not used' "$T/$N/u.err")"; fi
  done
  echo "$N:$R"
  cd "$T" && [ -n "$KEEP" ] || rm -rf "$T/$N"
}

new own_property       # a file sets a system property and a later expansion reads it
f src/a.clj '(ns a) (System/setProperty "adv.own" "1")'
f src/b.clj '(ns b (:require a)) (defmacro v [] (System/getProperty "adv.own")) (def y (v))'
unchanged '(prn b/y)'

new own_directory      # a file makes a directory if it is not there
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (when-not (.exists (io/file "target/logs")) (.mkdirs (io/file "target/logs")))'
f src/b.clj '(ns b (:require a)) (def y 1)'
unchanged '(prn b/y)'

new own_file           # a file keeps something in a file that it reads first
f src/a.clj '(ns a (:require [clojure.java.io :as io])) (def n (if (.exists (io/file "data/cache")) (slurp "data/cache") (do (spit "data/cache" "c") "c")))'
f src/b.clj '(ns b (:require a)) (def y a/n)'
unchanged '(prn b/y)'

exit $fail
