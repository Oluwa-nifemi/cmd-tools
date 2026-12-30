#!/bin/bash
# img/test/java_source.sh TOOL LAUNCHER: a .java file under :java-source-paths is edited, reverted, added, committed; in the same
# worktree and in new ones. Each start goes through LAUNCHER repl :headless (which runs lein or a recorded plan, and TOOL), and
# asks the REPL over nREPL what it runs. Also after an image was built for the state. Needs git, lein (offline is enough), python3.
# bash 3.2 + BSD tools. TEST_DIR for the files. Last line: failures: N
H=$(cd "$(dirname "$0")/.." && pwd)
T=${1:?TOOL}; L=${2:?LAUNCHER}
case $T in /*) ;; *) T=$PWD/$T ;; esac
W=${TEST_DIR:-${TMPDIR:-/tmp}/clj-image-java}; rm -rf "$W"; mkdir -p "$W/main/src/app" "$W/main/java/app" "$W/main/dev"; W=$(cd "$W" && pwd -P); cd "$W/main" || exit 1
export LEINLAUNCH_CACHE=$W/plans CLJ_IMAGE_CACHE=$W/cache LEINLAUNCH_EXEC=$T LEIN_OFFLINE=${LEIN_OFFLINE-1}
unset CLJ_IMAGE_JVM_OPTS JAVA_TOOL_OPTIONS
cat > project.clj <<'EOF'
(defproject app "0.1.0"
  :dependencies [[org.clojure/clojure "1.12.7"]]
  :source-paths ["src"] :java-source-paths ["java"]
  :profiles {:dev {:source-paths ["dev"]}})
EOF
printf 'target/\n.nrepl-port\n' > .gitignore
cat > dev/user.clj <<'EOF'
(ns user)
;; lein loads this file also in the JVM that runs javac, before there are classes
(when (.getResource (clojure.lang.RT/baseLoader) "app/J.class") (require 'app.core 'app.last))
EOF
cat > src/app/core.clj <<'EOF'
(ns app.core (:import app.J))
(defmacro at-expansion [] (J/version))            ; the build ran it: a string in compiled code
(def expanded (at-expansion))
(defn in-fn [] (J/version))
(defn typed [] (class (J/number)))                ; the call is linked to the return type
(def made (.name (J.)))                           ; run while loading
(defn const [] J/CONST)
EOF
cat > src/app/last.clj <<'EOF'
(ns app.last (:require [app.core :as c]))
(defmacro through [] (c/in-fn))
(def through-macro (through))
(def extra (try (.getName (Class/forName "app.Extra")) (catch ClassNotFoundException _ :none)))
EOF
jsrc() {    # jsrc DIR VERSION TYPE
  cat > "$1/java/app/J.java" <<EOF
package app;
public class J {
  public static final String CONST = "c$2";
  public static String version() { return "v$2"; }
  public static $3 number() { return ($3) 1; }
  public String name() { return "n$2"; }
}
EOF
}
jsrc . 1 long
git init -q . && git add -A && git -c user.name=t -c user.email=t@t commit -q -m one
PROBE='(prn [app.core/expanded (app.core/in-fn) (.getSimpleName (app.core/typed)) app.core/made (app.core/const) app.last/through-macro app.last/extra])'
fail=0; CMD=$L
start() {   # start NAME DIR EXPECTED [image]: the answer, and with "image" also that the start came from the image alone
  local r how
  (cd "$2" && python3 "$H/test/repl_eval.py" --log "$W/log" -e "$PROBE" -- "$CMD" repl :headless) > "$W/out" 2>&1
  r=$(grep -a '^\[' "$W/out" | head -1); [ -n "$r" ] || r=$(grep -a -o '\["v.*\]' "$W/out" | head -1)
  how=$(grep -a '^clj-image:\|^leinlaunch:' "$W/log" | sed "s#$W#W#g" | cut -c1-110 | tr '\n' ';')
  [ "$CMD" = "$L" ] || how=$CMD
  if [ "$r" != "$3" ]; then echo "FAIL $1: got $r, expected $3  ($how)"; tail -3 "$W/out"; fail=$((fail+1))
  elif [ "$4" = image ] && [ -n "$how" ]; then echo "FAIL $1: right, but not from the image alone: $how"; fail=$((fail+1))
  else echo "ok   $1: $r  (${how:-image alone})"; fi
}
want() { echo "[\"v$1\" \"v$1\" \"$2\" \"n$1\" \"c$1\" \"v$1\" ${3:-:none}]"; }
build() {   # the image for the present state of DIR
  (cd "$1" && P=$("$L" plan repl :headless) && "$T" build --cache "$CLJ_IMAGE_CACHE" --plan "$P") > "$W/build.log" 2>&1 || { echo "FAIL build in $1"; tail -5 "$W/build.log"; fail=$((fail+1)); }
}
start "first start, no image" . "$(want 1 Long)"
build .
start "unchanged" . "$(want 1 Long)" image
jsrc . 2 long;     start "method bodies and constant edited" . "$(want 2 Long)"
                   start "started again, nothing new" . "$(want 2 Long)"
jsrc . 3 double;   start "return type edited too" . "$(want 3 Double)"
build .;           start "image built for it" . "$(want 3 Double)" image
jsrc . 1 long;     start "edit undone" . "$(want 1 Long)"
printf 'package app;\npublic class Extra { }\n' > java/app/Extra.java
                   start "a .java file added" . "$(want 1 Long '"app.Extra"')"
rm java/app/Extra.java
CMD=lein;          start "that file deleted, lein itself (it keeps the class until lein clean)" . "$(want 1 Long '"app.Extra"')"
CMD=$L;            start "the same with the launcher" . "$(want 1 Long '"app.Extra"')"
rm target/classes/app/Extra.class
                   start "its class deleted too" . "$(want 1 Long)"
jsrc . 4 long;     start "edited again; main worktree at v4 from here" . "$(want 4 Long)"
git worktree add -q --detach "$W/wt1" HEAD
                   start "new worktree of the old commit" "$W/wt1" "$(want 1 Long)"
jsrc "$W/wt1" 5 double
                   start "edited in the new worktree" "$W/wt1" "$(want 5 Double)"
jsrc . 6 double;   git -c user.name=t -c user.email=t@t commit -q -a -m six; git worktree add -q --detach "$W/wt2" HEAD
                   start "new worktree of a commit that changes the .java file" "$W/wt2" "$(want 6 Double)"
build "$W/wt2";    start "image built there" "$W/wt2" "$(want 6 Double)" image
git worktree add -q --detach "$W/wt3" HEAD~1
jsrc "$W/wt3" 7 long
                   start "new worktree, edited before its first start" "$W/wt3" "$(want 7 Long)"
                   start "main worktree, last commit" . "$(want 6 Double)"
git checkout -q HEAD~1
                   start "main worktree switched to the old commit" . "$(want 1 Long)"
echo "failures: $fail"; [ $fail = 0 ]
