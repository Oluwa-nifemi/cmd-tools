#!/bin/sh
# relocation and image-hook tests. usage: sh test_reloc.sh   (needs ./leinlaunch)
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
. $W/run.sh
LL=$W/leinlaunch
T=$W/r; rm -rf $T; mkdir -p $T/home
export LEIN_HOME=$T/home
unset LEINLAUNCH_IMAGE_TOOL
FAIL=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAIL=1; }
g() { git -c user.email=a@b -c user.name=n "$@" >/dev/null 2>&1; }
norm() { grep -v '^end' "$1" | sed 's/form-init[0-9]*\.clj/form-initN.clj/g'; }
tree_of() { (cd $1 && find . -not -path './.git*' -not -path './target/*stale*' | sort; find . -name pom.properties | sort | xargs cat); }
# mk DIR EXTRA-PROJECT-KEYS : a small project
mk() {
  mkdir -p $1/src/app $1/dev
  cat > $1/project.clj <<EOF
(defproject demo/app "0.1.0"
  :dependencies [[org.clojure/clojure "1.12.7"] [nrepl "1.8.0"]]
  :jvm-opts ["-Xmx512m"]
  :global-vars {*print-length* 77}
  :injections [(require 'app.inj)]
  :repl-options {:init-ns app.core :init (def from-init 41)}
  $2)
EOF
  echo '(ns app.core)' > $1/src/app/core.clj; echo '(ns app.inj)' > $1/src/app/inj.clj; : > $1/dev/user.clj
  printf 'target\n.nrepl-port\ncheckouts\nprofiles.clj\n' > $1/.gitignore
}
repo() { (cd $1 && git init -q . && g add -A && g commit -m one); }
# prove NAME WT1 WT2 [lein-args...] : plan moved from WT1 must equal the plan real lein makes for WT2
prove() {
  name=$1 a=$2 b=$3; shift 3; [ $# -gt 0 ] || set -- repl :headless
  export LEINLAUNCH_CACHE=$T/c-$name
  cd $a; start $name-a $LL "$@" || { bad "$name: first lein run"; return; }; stop
  rm -rf $T/keep; cp -a $b $T/keep
  cd $b; P=$($LL plan "$@" 2>$T/$name.err) || { bad "$name: not relocated: $(cat $T/$name.err)"; return; }
  norm $P > $T/$name.moved; tree_of $b > $T/$name.moved.tree
  cd $T; rm -rf $b; cp -a $T/keep $b   # same pristine worktree again, this time for real lein
  export LEINLAUNCH_CACHE=$T/real-$name
  cd $b; start $name-b $LL "$@" || { bad "$name: real lein run"; return; }; stop
  P=$($LL plan "$@" 2>/dev/null) || { bad "$name: no real plan"; return; }
  norm $P > $T/$name.real; tree_of $b > $T/$name.real.tree
  if cmp -s $T/$name.moved $T/$name.real && cmp -s $T/$name.moved.tree $T/$name.real.tree; then ok "$name: plan ($(wc -l < $T/$name.real) records) and tree equal to lein's"
  else bad "$name: differs"; diff $T/$name.moved $T/$name.real | head; diff $T/$name.moved.tree $T/$name.real.tree | head; fi
}

# 1 git worktree; dev path and dev-resources only in a profile; second root has the first as a prefix
mk $T/s1/wt ':profiles {:dev {:source-paths ["dev"]}}'; repo $T/s1/wt; (cd $T/s1/wt && g worktree add $T/s1/wt-2)
prove basic $T/s1/wt $T/s1/wt-2
# and back with a new commit: revision must be the new HEAD
(cd $T/s1/wt && g worktree add $T/s1/third && cd $T/s1/third && echo x > n && g add n && g commit -m two)
export LEINLAUNCH_CACHE=$T/c-basic; cd $T/s1/third
if $LL plan repl :headless >/dev/null 2>&1 && grep -q "revision=$(git rev-parse HEAD)" target/classes/META-INF/maven/demo/app/pom.properties; then ok "revision is this worktree's HEAD"; else bad "revision"; fi
# 2 no git, a separate copy
mk $T/s2/one ''; cp -a $T/s2/one $T/s2/two; prove nogit $T/s2/one $T/s2/two
# 3 custom paths that do not exist in a fresh checkout, and target/%s
mk $T/s3/one ':source-paths ["src" "gen/src"] :resource-paths ["etc"] :test-paths ["spec"] :target-path "target/%s"'; repo $T/s3/one; (cd $T/s3/one && g worktree add $T/s3/two)
prove fresh-dirs $T/s3/one $T/s3/two
# 4 relative path leaving the root, sibling worktrees share it
mkdir -p $T/s4/shared; mk $T/s4/one ':source-paths ["src" "../shared"]'; repo $T/s4/one; (cd $T/s4/one && g worktree add $T/s4/two)
prove dotdot-same $T/s4/one $T/s4/two
# 5 worktree nested inside the main one
mk $T/s5/main ''; repo $T/s5/main; (cd $T/s5/main && g worktree add $T/s5/main/.worktrees/x)
prove nested $T/s5/main $T/s5/main/.worktrees/x
# 6 checkout outside both roots, project profiles.clj, user profile, with-profile
mkdir -p $T/s6/lib/src/lib; echo '(defproject demo/lib "1" :dependencies [])' > $T/s6/lib/project.clj
echo '{:user {:jvm-opts ["-Duser.x=1"]}}' > $T/home/profiles.clj
mk $T/s6/one ''; repo $T/s6/one; (cd $T/s6/one && g worktree add $T/s6/two)
for d in one two; do mkdir $T/s6/$d/checkouts; ln -s $T/s6/lib $T/s6/$d/checkouts/lib; echo '{:extra {:jvm-opts ["-Dp.x=1"]}}' > $T/s6/$d/profiles.clj; done
prove checkouts-profiles $T/s6/one $T/s6/two with-profile +extra repl :headless
rm $T/home/profiles.clj

# refusals. No lein is run: "plan" must say why (the cache of test 1 holds a sibling)
export LEINLAUNCH_CACHE=$T/c-basic
B=$T/s1/wt
fresh() { rm -rf $T/s1/n; (cd $B && g worktree prune && g worktree add --detach $T/s1/n); cd $T/s1/n; }
refuse() { # label expected-text [env...]
  label=$1 want=$2; shift 2
  out=$(env "$@" $LL plan repl :headless 2>&1); rc=$?
  if [ $rc = 3 ] && echo "$out" | grep -q -- "$want"; then ok "refused: $label"; else bad "$label (rc=$rc): $out"; fi
}
# variant LABEL WANT KEYS: the pin or check fires before or after finding a sibling
variant() { fresh; sed -i.bak "s|:jvm-opts|$3 :jvm-opts|" project.clj; rm project.clj.bak; refuse "$1" "$2"; }
fresh; if $LL plan repl :headless >/dev/null 2>&1; then ok "control: unchanged worktree is reused"; else bad "control"; fi
fresh; echo x > .lein-env; refuse ".lein-env" "lein-env"
variant ":scm" "scm can move" ':scm {:dir ".."}'
fresh; mv project.clj real.clj; ln -s real.clj project.clj; refuse "project.clj symlink" "symlink"
fresh; rm -rf src; refuse "default src/ absent" "src/ is absent"
fresh; refuse "a jar of the sibling changed or gone (other HOME)" "no cached plan" HOME=$T/home2
# cases that need a sibling recorded with the same config
again() { # LABEL WANT SETUP-KEYS NEWDIR [env...]
  label=$1 want=$2 keys=$3 new=$4; shift 4
  export LEINLAUNCH_CACHE=$T/c-x; rm -rf $T/c-x $T/x; mk $T/x/a "$keys"; [ -n "$PREP" ] && (cd $T/x/a && eval "$PREP")
  cd $T/x/a; env "$@" sh -c ". $W/run.sh; export LEIN_HOME=$T/home LEINLAUNCH_CACHE=$T/c-x; start x $LL repl :headless && stop" || { bad "$label: setup"; return; }
  mkdir -p $(dirname $T/x/$new); cp -a $T/x/a $T/x/$new; rm -rf $T/x/$new/target; cd $T/x/$new; [ -n "$POST" ] && eval "$POST"
  refuse "$label" "$want" "$@"
}
mkdir -p $T/shared
PREP= POST= again "../shared from another parent" "different places" ':source-paths ["src" "../../shared-x"]' deeper/b
PREP='mkdir -p lib && : > lib/x.jar' POST= again "jar inside the project on the classpath" "file inside the project" ':resource-paths ["lib/x.jar"]' b
PREP= POST= again "environment variable naming a worktree" "environment" '' b LEIN_X=$T/x/a/src
ln -sfn $T/x/a/src $T/link
PREP= POST= again "config path reaching a worktree through a symlink" "leads into one worktree" ":source-paths [\"src\" \"$T/link\"]" b
PREP= POST= again "config naming a worktree literally" "names a worktree" ":source-paths [\"src\" \"$T/x/a/dev\"]" b
PREP='mkdir -p mod/c checkouts && echo "(defproject demo/c \"1\")" > mod/c/project.clj && ln -s ../mod/c checkouts/c' POST= again "checkout inside the project" "checkout lies inside" '' b
# differing per-worktree file: there is simply no sibling
export LEINLAUNCH_CACHE=$T/c-basic; fresh; echo '{:dev {:jvm-opts ["-Dz=1"]}}' > profiles.clj; refuse "profiles.clj only here" "no cached plan"
fresh; echo '{:bind "127.0.0.1"}' > .nrepl.edn; refuse ".nrepl.edn only here" "no cached plan"

# ---- image tool hook ----
export LEINLAUNCH_CACHE=$T/c-img LEINLAUNCH_IMAGE_TOOL=$W/stand-in.sh STAND_LOG=$T/stand.log LEINLAUNCH_IMAGE_HOME=$T/images STAND_BUILD_SECONDS=3
: > $STAND_LOG
mk $T/i/one ''; repo $T/i/one; (cd $T/i/one && g worktree add $T/i/two && g worktree add --detach $T/i/three)
waitbuilt() { n=0; while [ $(grep -c '^built' $STAND_LOG) -lt $1 ] && [ $n -lt 100 ]; do sleep 0.2; n=$((n+1)); done; }
cd $T/i/one; start img $LL repl :headless; waitbuilt 1
[ $(grep -c '^built' $STAND_LOG) = 1 ] && ok "miss: build started from the captured plan, REPL up" || bad "no build after miss"
stop
out=$($LL repl :headless 2>&1); case $out in *"STAND-IN START"*) ok "hit with image: start program ran" ;; *) bad "start: $out" ;; esac
cd $T/i/two; out2=$($LL repl :headless 2>&1); case $out2 in *"reusing"*"STAND-IN START $(echo "$out" | awk '/STAND-IN/{print $3}')"*) ok "second worktree: relocated, same image dir" ;; *) bad "two: $out2" ;; esac
# failure: one line, source start as before, one build across worktrees
rm $T/images/*/image; : > $STAND_LOG
for d in one two three; do (cd $T/i/$d; rm -f .nrepl-port; $LL repl :headless > $T/i/$d.log 2>&1 </dev/null & echo $! > $T/i/$d.pid); done
for d in one two three; do n=0; while [ ! -s $T/i/$d/.nrepl-port ] && [ $n -lt 300 ]; do sleep 0.2; n=$((n+1)); done; done
waitbuilt 1; sleep 1
[ $(cat $T/i/one.log $T/i/two.log $T/i/three.log | grep -c 'starting from source: no image built yet') = 3 ] && ok "no image: one line each, three source starts" || { bad "source fallback"; cat $T/i/*.log; }
n=$(grep -c '^built' $STAND_LOG); [ $n = 1 ] && ok "three concurrent worktrees, one build" || bad "builds: $n"
for d in one two three; do p=$(cat $T/i/$d.pid); [ -s $T/i/$d/.nrepl-port ] || bad "$d did not start"; kill $p; tail --pid=$p -f /dev/null; done
: > $STAND_LOG; rm $T/images/*/image; cd $T/i/one
start f env STAND_FAIL=build $LL repl :headless && { ok "failing build does not disturb the REPL"; sleep 4; stop; }
[ -f $T/images/*/image ] && bad "failed build left an image"
STAND_BUILD_SECONDS=0 ; : > $STAND_LOG
start f2 env STAND_FAIL=check $LL repl :headless && { grep -q 'stand-in told to fail' $T/t-f2 2>/dev/null; grep -q 'starting from source: stand-in told to fail' $W/t/f2.log && ok "failing check: reason shown, source start" || bad "check message"; stop; }
start m env LEINLAUNCH_IMAGE_TOOL=/nonexistent $LL repl :headless && { grep -q 'starting from source: image tool failed' $W/t/m.log && ok "missing tool: source start" || bad "missing tool"; stop; }
unset LEINLAUNCH_IMAGE_TOOL; : > $STAND_LOG
start o $LL repl :headless && { [ ! -s $STAND_LOG ] && ! grep -q 'source' $W/t/o.log && ok "no tool installed: hook off" || bad "hook not off"; stop; }
ls $T/images | wc -l | sed 's/ //g; s/^/image directories for three worktrees: /'
echo "FAIL=$FAIL"
