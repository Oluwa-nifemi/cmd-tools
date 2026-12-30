#!/bin/sh
# invalidation tests. Needs ./leinlaunch built. Run: flock /workspace/bench.lock sh test.sh
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
sh $W/mkfixture.sh
# private local repo so jars can be replaced
M=$W/t/m2; mkdir -p $M/org $M/demo/lib/1.0-SNAPSHOT
cp -a ~/.m2/repository/org/clojure $M/org/; cp -a ~/.m2/repository/nrepl $M/; cp -a ~/.m2/repository/org/nrepl $M/org/; [ -d ~/.m2/repository/org/sonatype ] && cp -a ~/.m2/repository/org/sonatype $M/org/
mkdir -p $W/t/j && echo '(ns demo.lib) (def v 1)' > $W/t/j/x.clj
mklib() { mkdir -p $W/t/jar/demo; echo "(ns demo.lib) (def v $1)" > $W/t/jar/demo/lib.clj; (cd $W/t/jar && $JAVA_HOME/bin/jar cf $M/demo/lib/1.0-SNAPSHOT/lib-1.0-SNAPSHOT.jar demo); }
. $W/run.sh
mklib 1
echo '<project><modelVersion>4.0.0</modelVersion><groupId>demo</groupId><artifactId>lib</artifactId><version>1.0-SNAPSHOT</version></project>' > $M/demo/lib/1.0-SNAPSHOT/lib-1.0-SNAPSHOT.pom
cd $W/t/app
sed -i.bak "s|:source-paths|:local-repo \"$M\" :source-paths|; s|\[nrepl \"1.8.0\"\]|[nrepl \"1.8.0\"] [demo/lib \"1.0-SNAPSHOT\"]|" project.clj && rm project.clj.bak
cp project.clj $W/t/project.orig
LL=$W/leinlaunch
FAIL=0
run() { start r $LL repl :headless || { FAIL=1; return 1; }; }
ev() { python3 $W/nrepl.py $PORT "$1"; }
chk() { # chk EXPECT(hit|miss|fallback) LABEL [env...] -- [lein args]
  want=$1; label=$2; shift 2
  out=$(env "$@" 2>&1); rc=$?
  case "$rc:$out" in 0:*) got=hit;; 3:*"using plain lein"*) got=fallback;; 3:*miss*) got=miss;; *) got="?$rc";; esac
  if [ $got = $want ]; then r=ok; else r=FAIL; FAIL=1; fi
  printf '%-4s %-8s %s :: %s\n' $r $got "$label" "$(echo "$out" | grep -v '/.*\.plan$' | sed "s|$W|W|g; s/^leinlaunch: //" | head -1 | cut -c1-120)"
}
P="$LL plan repl :headless"
chk miss "empty cache" $P
run; ev '(do (require (quote demo.lib)) [demo.lib/v (app.core/hi)])'; stop
chk hit "after first launch" $P
chk hit "unrelated env var" FOO=2 $P
run; echo "env passthrough: $(FOO=x; ev '(System/getenv "FOO")')"; stop
chk miss "LEIN_JVM_OPTS" LEIN_JVM_OPTS=-Xss2m $P
chk miss "LEIN_REPL_PORT" LEIN_REPL_PORT=5555 $P
chk miss "JVM_OPTS" JVM_OPTS=-Da=1 $P
chk miss "JAVA_TOOL_OPTIONS" JAVA_TOOL_OPTIONS=-Da=1 $P
chk miss "port argument" $LL plan repl :headless :port 5999
chk miss "with-profile" $LL plan with-profile +dev repl :headless
chk hit "plain repl shares the headless plan" $LL plan repl
chk miss "other JDK path (JAVA_CMD)" JAVA_CMD=$(command -v python3) $P
cp $(command -v lein) $W/t/lein2; echo '# changed' >> $W/t/lein2
chk miss "different lein script" LEINLAUNCH_LEIN=$W/t/lein2 $P
edit() { cp project.clj project.save; sed -i.bak "$1" project.clj; rm project.clj.bak; }
undo() { cp project.save project.clj; rm project.save; }
edit 's/Xmx512m/Xmx600m/'; chk miss "project.clj edit" $P; undo
chk hit "project.clj restored" $P
edit 's/:source-paths/:version-x ~(System\/getenv "X") :source-paths/'; chk fallback "unquote in project.clj" $P; undo
edit 's/:source-paths/:x #=(slurp "a") :source-paths/'; chk fallback "read-eval" $P; undo
edit 's/:source-paths/:middleware [a\/b] :source-paths/'; chk fallback ":middleware" $P; undo
edit 's/:source-paths/:plugins [[foo\/bar "1.0"]] :source-paths/'; chk fallback "untrusted plugin" $P; undo
edit 's/:source-paths/:aot :all :source-paths/'; chk fallback ":aot" $P; undo
edit 's/:source-paths/:profiles {:uberjar {:aot :all}} :source-paths/'; chk miss ":aot only in :uberjar (cacheable)" $P; undo
edit 's/"1.0-SNAPSHOT"\]/"[1.0,2.0)"]/'; chk fallback "version range" $P; undo
cp project.clj project.save; echo '(def y 1)' >> project.clj; chk fallback "extra top-level form" $P; undo
mkdir -p $LEIN_HOME/profiles.d
echo '{:user {:jvm-opts ["-Du=1"]}}' > $LEIN_HOME/profiles.clj; chk miss "user profiles.clj" $P; rm $LEIN_HOME/profiles.clj
echo '{:jvm-opts ["-Dd=1"]}' > $LEIN_HOME/profiles.d/z.clj; chk miss "profiles.d" $P; rm $LEIN_HOME/profiles.d/z.clj
echo '(println 1)' > $LEIN_HOME/init.clj; chk fallback "init.clj" $P; rm $LEIN_HOME/init.clj
echo 'export FOO=1' > .leinrc; chk fallback ".leinrc" $P; rm .leinrc
echo '{:dev {:jvm-opts ["-Dp=1"]}}' > profiles.clj; chk miss "project profiles.clj" $P; rm profiles.clj
echo '{:bind "127.0.0.1"}' > .nrepl.edn; chk miss ".nrepl.edn" $P; rm .nrepl.edn
mkdir -p checkouts ../co/src; echo '(defproject demo/co "1" :dependencies [])' > ../co/project.clj; ln -s ../../co checkouts/co; chk miss "checkout added" $P; rm -r checkouts
chk hit "all restored" $P
# java sources
sed -i.bak 's/v1/v2/' java/j/Hello.java; rm java/j/Hello.java.bak
chk miss "java source edit" $P
run; echo "after java edit, hi => $(ev '(app.core/hi)')"; stop
chk hit "after recompile" $P
rm target/classes/j/Hello.class 2>/dev/null || find target -name Hello.class -delete; chk miss "class file deleted" $P
run; stop
rm -rf target; chk miss "lein clean (target removed)" $P
run; echo "after clean, hi => $(ev '(app.core/hi)')"; stop
chk hit "steady" $P
mklib 2; chk miss "SNAPSHOT jar replaced" $P
run; echo "lib v => $(ev '(do (require (quote demo.lib)) demo.lib/v)')"; stop
chk hit "steady" $P
mv $M/demo/lib/1.0-SNAPSHOT/lib-1.0-SNAPSHOT.jar $W/t/held.jar; chk miss "jar removed" $P; mv $W/t/held.jar $M/demo/lib/1.0-SNAPSHOT/lib-1.0-SNAPSHOT.jar
run; stop
PLAN=$($P); cp $PLAN $W/t/plan.save
grep -c '^day' $PLAN | sed 's/^/day-stamp lines: /'
head -c 500 $W/t/plan.save > $PLAN; chk miss "truncated plan" $P
sed 's/Xmx512m/Xmx513m/' $W/t/plan.save > $PLAN; chk miss "tampered plan" $P; cp $W/t/plan.save $PLAN
# git revision: a new commit is a hit, and pom.properties follows HEAD as under lein
g() { git -c user.email=a@b -c user.name=n "$@" >/dev/null; }
git init -q . && g add -A src project.clj && g commit -m one
run; stop
echo x > n.txt; g add n.txt; g commit -m two
chk hit "new commit" $P
run; stop
if grep -q "revision=$(git rev-parse HEAD)" target/classes/META-INF/maven/demo/app/pom.properties; then echo "ok   pom revision follows HEAD"; else echo "FAIL pom revision"; FAIL=1; fi
rm -rf .git
# second worktree
cp -R $W/t/app $W/t/app2; rm -rf $W/t/app2/target
cd $W/t/app2; chk hit "second worktree: the sibling's plan and javac output are reused" $P
run; echo "worktree2 paths leaking from app/: $(ev '(count (filter #(re-find #"t/app/" (str %)) (concat (vals (System/getProperties)) [(System/getProperty "java.class.path")])))')  cwd=$(ev '(System/getProperty "user.dir")' | sed "s|$W|W|")"; stop
chk hit "second worktree again" $P
cd $W/t/app; chk hit "first worktree still" $P
# concurrent launches from an empty cache, then from a warm one
rm -rf $LEINLAUNCH_CACHE
for round in cold warm; do
  pids=""; for i in 1 2; do $LL repl :headless >$W/t/c$i.log 2>&1 </dev/null & pids="$pids $!"; done
  timeout 200 sh -c "while [ \$(cat $W/t/c1.log $W/t/c2.log | grep -c 'nREPL server started') -lt 2 ]; do sleep 0.2; done"
  echo "concurrent $round: $(cat $W/t/c1.log $W/t/c2.log | grep -c 'nREPL server started')/2 servers, not-cached=$(cat $W/t/c?.log | grep -c 'not cached')"
  for p in $pids; do c=$(ps -o pid= --ppid $p); kill $c $p 2>/dev/null; wait $p 2>/dev/null; for q in $c; do tail --pid=$q -f /dev/null; done; done
done
chk hit "after concurrency" $P
echo "leftover state/tmp files: $(find $LEINLAUNCH_CACHE -name 'state-*' -o -name '*tmp-*' | wc -l)"
# combine hooks
start r env LEINLAUNCH_JVM_OPTS=-Dhook=yes LEINLAUNCH_CP_PREPEND=/nonexist.jar $LL repl :headless && { echo "hooks: $(ev '[(System/getProperty "hook") (subs (System/getProperty "java.class.path") 0 13)]')"; stop; }
printf '#!/bin/sh\necho EXEC-HOOK "$1"\n' > $W/t/hook.sh; chmod +x $W/t/hook.sh
LEINLAUNCH_EXEC=$W/t/hook.sh $LL repl :headless | sed "s|$W|W|"
echo "FAIL=$FAIL"
