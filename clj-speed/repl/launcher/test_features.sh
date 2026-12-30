#!/bin/sh
# A fixture with the features of the real project.clj, together: unquote of a slurped EDN file, three plugins,
# inactive profiles with RELEASE and :aot, ^:skip-aot, target/%s/, Java sources, regexes, a user profile.
# usage: sh test_features.sh        (needs ./leinlaunch; downloads the plugins into its own repository)
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W
. "${TOOLS:-/workspace/tools}/env.sh"
T=$W/ft; LL=$W/leinlaunch; FAIL=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAIL=1; }
# a private home: the plugins must not be installed into the shared repository
if [ ! -d $T/home/.m2 ]; then
  mkdir -p $T/home/.m2/repository/org
  cp -a ~/.m2/repository/org/clojure ~/.m2/repository/org/nrepl $T/home/.m2/repository/org/
  cp -a ~/.m2/repository/nrepl $T/home/.m2/repository/
fi
rm -rf $T/p $T/lein $T/cache $T/cache-real $T/wt* $T/pristine $T/home/.m2/repository/com/github/clj-kondo/lein-clj-kondo; mkdir -p $T/lein $T/p/src/some/path $T/p/dev $T/p/java/j
export HOME=$T/home LEIN_HOME=$T/lein LEINLAUNCH_CACHE=$T/cache LEIN_JVM_OPTS="-XX:+TieredCompilation -XX:TieredStopAtLevel=1 -Duser.home=$T/home"
unset LEIN_OFFLINE LEINLAUNCH_TRUSTED_PLUGINS
cd $T/p
cat > project.clj <<'EOF'
(defproject acme/app "1.2.3"
  :description "the features of the real project (~ in a string is harmless)"
  :dependencies ~(into (-> "src/some/path/deps.edn" slurp read-string) '[[nrepl "1.8.0"]])
  :plugins [[com.ebaxt.lein-ver "1.2.0"]
            [dev.weavejester/lein-cljfmt "0.16.4"]]
  :lein-ver {:src-path "src"}
  :main ^:skip-aot some.ns
  :target-path "target/%s/"
  :java-source-paths ["java"]
  :javac-options ["--release" "21"]
  :jar-exclusions [#"\.swp" #"[0-9]"]
  :test-selectors {:default (fn [m] (not (re-find #"(int|slow)" (str (:ns m)))))}
  :repl-options {:init-ns user :timeout 1200000}
  :profiles {:dev {:source-paths ["dev"]}
             :lint {:plugins [[com.github.clj-kondo/lein-clj-kondo "2026.12.07"]]}
             :legacy {:dependencies [[org.clojure/data.csv "RELEASE"]]}
             :uberjar {:aot :all}})
EOF
printf '; read by project.clj\n[[org.clojure/clojure "1.12.7"]]\n' > src/some/path/deps.edn
echo '(ns some.ns)' > src/some/ns.clj
echo '(ns user)' > dev/user.clj
echo 'package j; public class Hello { public static String hi() { return "v1"; } }' > java/j/Hello.java
echo '{:user {:dependencies [[org.clojure/data.json "2.5.2"]] :aliases {"fmt" ["cljfmt" "fix"]} :jvm-opts ["-Xmx4g"]}}' > $T/lein/profiles.clj
cat > $T/dump.clj <<'EOF'
(let [rt (java.lang.management.ManagementFactory/getRuntimeMXBean)]
  (doseq [l (concat (for [e (clojure.string/split (System/getProperty "java.class.path") #":")] (str "cp " e))
                    (for [a (.getInputArguments rt)] (str "jvmarg " a))
                    (for [[k v] (sort (into {} (System/getProperties))) :when (not= k "java.class.path")] (str "prop " k "=" (pr-str v)))
                    (for [[k v] (sort (into {} (System/getenv))) :when (not (#{"SHLVL" "_" "TRAMPOLINE_FILE"} k))] (str "env " k "=" (pr-str v)))
                    (for [n (sort (loaded-libs))] (str "lib " n))
                    [(str "ns " *ns*) (str "cwd " (.getCanonicalPath (java.io.File. "."))) (str "java " (j.Hello/hi))])]
    (println l)))
EOF
. $W/run.sh
export LEIN_HOME=$T/lein LEINLAUNCH_CACHE=$T/cache; unset LEIN_OFFLINE
dump() { python3 $W/nrepl.py $PORT "$(cat $T/dump.clj)" | sed 's/form-init[0-9-]*/form-initN/g'; }

start plain lein repl :headless || { echo "plain lein cannot start the fixture"; exit 1; }; dump > $T/plain.dump; stop
start miss $LL repl :headless && dump > $T/miss.dump; stop
if grep -q 'leinlaunch: not cached\|plain lein' $W/t/miss.log; then bad "miss: $(grep leinlaunch $W/t/miss.log)"; fi
if $LL plan repl :headless >/dev/null 2>&1; then ok "the fixture is cached, with no variable set"; else bad "no plan: $($LL plan repl :headless 2>&1)"; fi
start hit $LL repl :headless && dump > $T/hit.dump; stop
grep -q 'leinlaunch' $W/t/hit.log && bad "hit printed: $(grep leinlaunch $W/t/hit.log)"
if [ -s $T/plain.dump ] && cmp -s $T/plain.dump $T/hit.dump; then ok "hit equals plain lein ($(wc -l < $T/plain.dump) facts: classpath, JVM args, properties, env, libs, ns, cwd, Java class)"
else bad "hit differs from plain lein"; diff $T/plain.dump $T/hit.dump | head; fi

# each case: change something, ask for the plan, restore
chk() { # chk hit|miss|fallback LABEL TEXT-IN-REASON [args...]
  want=$1 label=$2 text=$3; shift 3; [ $# -gt 0 ] || set -- repl :headless
  out=$($LL plan "$@" 2>&1); rc=$?
  case "$rc:$out" in 0:*) got=hit;; 3:*"using plain lein"*) got=fallback;; 3:*miss*) got=miss;; *) got="?$rc";; esac
  if [ $got = $want ] && echo "$out" | grep -qF -- "$text"; then ok "$want: $label"; else bad "$label: got $got: $out"; fi
}
cp project.clj $T/project.orig; cp src/some/path/deps.edn $T/deps.orig; cp $T/lein/profiles.clj $T/user.orig
restore() { cp $T/project.orig project.clj; cp $T/deps.orig src/some/path/deps.edn; cp $T/user.orig $T/lein/profiles.clj; rm -rf profiles.clj $T/lein/profiles.d; }
sub() { python3 - "$1" "$2" <<'EOF'
import sys
s = open('project.clj').read(); assert sys.argv[1] in s, sys.argv[1]
open('project.clj', 'w').write(s.replace(sys.argv[1], sys.argv[2], 1))
EOF
}
dep() { sub '(into (-> "src/some/path/deps.edn" slurp read-string)' "$1"; }
# -- the unquote
dep '(into (System/getProperties)'; chk fallback "a function off the allow-list" "System/getProperties"; restore
dep '(into more-deps'; chk fallback "a symbol reference" "more-deps"; restore
dep '(into (str "x")'; chk fallback "str" "str is not"; restore
dep '(into (-> "/etc/hostname" slurp read-string)'; chk fallback "slurp of an absolute path" "literal relative path"; restore
dep '(into (-> "http://x/y" slurp read-string)'; chk fallback "slurp of a URL" "literal relative path"; restore
dep '(into (-> (vec "x") slurp read-string)'; chk fallback "slurp of a computed path" "literal relative path"; restore
dep '(into (read-string "#=(java.lang.System/exit 1)")'; chk fallback "read-string of a literal" "read-string of anything"; restore
dep '(into (-> "src/some/path/deps.edn" slurp read-string eval)'; chk fallback "eval in the thread" "eval"; restore
dep '(into @(future [])'; chk fallback "deref" "reader syntax"; restore
dep '(into #=(vector)'; chk fallback "read-eval" "#="; restore
sub '"1.2.3"' '"1.2.3" :url ~(-> "src/some/path/deps.edn" slurp)'; chk fallback "unquote outside :dependencies" "unquote"; restore
sub ':lint {' ':bad {:jvm-opts ~(vector "-Da=1")} :lint {'; chk fallback "unquote in an inactive profile's :jvm-opts" "unquote"; restore
echo '[[org.clojure/clojure #=(str "1.12.7")]]' > src/some/path/deps.edn; chk fallback "#= in the slurped file" "#="; restore
rm src/some/path/deps.edn; chk fallback "slurped file missing" "slurps"; restore
echo '[[org.clojure/clojure "RELEASE"]]' > src/some/path/deps.edn; chk fallback "RELEASE in the slurped file" "floating"; restore
echo '[[org.clojure/clojure "[1.11,1.13)"]]' > src/some/path/deps.edn; chk fallback "range in the slurped file" "floating"; restore
echo '[[org.clojure/clojure "1.12.6"]]' > src/some/path/deps.edn; chk miss "slurped file edited" "no cached plan"; restore
(cd src && chk fallback "run from a subdirectory" "project root"); 
chk hit "everything restored" ""
# -- plugins
sub 'lein-cljfmt "0.16.4"' 'lein-cljfmt "0.16.3"'; chk fallback "a plugin version nobody read, not downloaded" "not found in ~/.m2"; restore
sub '[com.ebaxt.lein-ver "1.2.0"]' '[lein-environ "1.2.0"] [com.ebaxt.lein-ver "1.2.0"]'; chk fallback "another plugin, not downloaded" "not found in ~/.m2"; restore
J=$HOME/.m2/repository/dev/weavejester/lein-cljfmt/0.16.4/lein-cljfmt-0.16.4.jar; cp -p $J $T/jar.orig; echo x >> $J; chk fallback "audited version, different jar" "differs from the audited one"; cp $T/jar.orig $J
# the jar was rewritten, so its identity changed: record again
start again $LL repl :headless && stop; chk hit "after restoring the jar and one more run" ""
# -- which profiles are active
chk fallback "with-profile +lint before its plugin was ever downloaded" "not found" with-profile +lint repl :headless
start lint $LL with-profile +lint repl :headless && stop     # plain lein fetches it
start lint2 $LL with-profile +lint repl :headless && stop    # recorded
chk hit "with-profile +lint: clj-kondo active, audited" "" with-profile +lint repl :headless
chk fallback "with-profile +legacy (RELEASE)" "floating" with-profile +legacy repl :headless
chk fallback "with-profile legacy" "floating" with-profile legacy repl :headless
chk fallback "with-profile +uberjar (:aot)" ":aot" with-profile +uberjar repl :headless
chk miss "with-profile -dev" "no cached plan" with-profile -dev repl :headless
sub ':lint {' ':default [:legacy] :lint {'; chk fallback ":default composite pulls in :legacy" "floating"; restore
sub ':dev {:source-paths ["dev"]}' ':dev [:devbase :legacy] :devbase {:source-paths ["dev"]}'; chk fallback ":dev composite pulls in :legacy" "floating"; restore
sub ':legacy {' ':legacy ^{:repl true} {'; chk fallback "^{:repl true} profile" "floating"; restore
sub ':legacy {' ':repl {'; chk fallback "a :repl profile" "floating"; restore
sub ':legacy {' ':user {'; chk fallback "a project :user profile" "floating"; restore
echo '{:user [:legacy {}]}' > $T/lein/profiles.clj; chk fallback "user profiles.clj makes :legacy active" "floating"; restore
mkdir $T/lein/profiles.d; echo '[:uberjar]' > $T/lein/profiles.d/dev.clj; chk fallback "profiles.d makes :uberjar active" ":aot"; restore
echo '{:dev [:uberjar {}]}' > profiles.clj; chk fallback "project profiles.clj makes :uberjar active" ":aot"; restore
with_user() { echo "$1" > $T/lein/profiles.clj; }
with_user '{:user {:aliases {"repl" ["run"]}}}'; chk fallback "an alias that replaces repl" "alias"; restore
with_user '{:user {:dependencies [[org.clojure/data.json "RELEASE"]]}}'; chk fallback "RELEASE in the user profile" "floating"; restore
chk hit "everything restored" ""

# ---- a new worktree of this fixture ----
g() { git -c user.email=a@b -c user.name=n "$@" >/dev/null 2>&1; }
printf 'target\n.nrepl-port\nprofiles.clj\n' > .gitignore
rm -rf target $T/cache $T/wt*; g init -q . ; g add -A; g commit -m one
start main $LL repl :headless && stop       # fresh: lein runs javac, and its output is recorded
ls $T/cache/rel/*/javac/j/Hello.class >/dev/null 2>&1 && ok "javac output recorded by content" || bad "no javac store: $(grep leinlaunch $W/t/main.log)"
# target/<8 hex>/stale is a classpath cache that lein's javac step writes for itself
tree_of() { (find . -not -path './.git*' -not -path './target/*stale*' | grep -v '^./target/[0-9a-f]\{8\}$' | sort; find . -name pom.properties | sort | xargs cat; find . -name '*.class' | sort | xargs sha1sum); }
# the pristine copy has new inodes, so stamps of its own files (and the key, which holds them) differ
norm() { grep -v '^end\|^key' "$1" | sed 's/form-init[0-9]*\.clj/form-initN.clj/g; s/^\(stamp\ttree\t.*\/classes\t\).*/\1*/'; }

g worktree add $T/wt1; cd $T/wt1
start first $LL repl :headless && dump > $T/first.dump; stop
if grep -q 'leinlaunch: reusing' $W/t/first.log && ! grep -q 'miss\|plain lein\|Compiling' $W/t/first.log; then ok "first start in a new worktree is a hit (no lein, no javac)"
else bad "first start: $(grep 'leinlaunch\|Compil' $W/t/first.log)"; fi
start plain lein repl :headless && dump > $T/wtplain.dump; stop
cmp -s $T/first.dump $T/wtplain.dump && [ -s $T/first.dump ] && ok "and equals plain lein there" || { bad "differs from plain lein in the worktree"; diff $T/first.dump $T/wtplain.dump | head; }

# moved plan and resulting tree against what real lein makes from the same pristine worktree
cd $T; g -C $T/p worktree add $T/wt2; cp -a $T/wt2 $T/pristine; cd $T/wt2
P=$($LL plan repl :headless 2>$T/wt2.err) && norm $P > $T/moved.plan || bad "wt2: $(cat $T/wt2.err)"
tree_of > $T/moved.tree
cd $T; rm -rf wt2; cp -a pristine wt2; cd wt2
export LEINLAUNCH_CACHE=$T/cache-real; start real $LL repl :headless && stop
P=$($LL plan repl :headless) && norm $P > $T/real.plan; tree_of > $T/real.tree
export LEINLAUNCH_CACHE=$T/cache
cmp -s $T/moved.plan $T/real.plan && ok "moved plan equals lein's ($(wc -l < $T/real.plan) records)" || { bad "plans differ"; diff $T/moved.plan $T/real.plan | head; }
cmp -s $T/moved.tree $T/real.tree && ok "tree, pom.properties and class bytes equal lein's" || { bad "trees differ"; diff $T/moved.tree $T/real.tree | head; }

# unsafe variations in a new worktree
fresh() { cd $T; rm -rf $T/wtx; g -C $T/p worktree prune; g -C $T/p worktree add --detach $T/wtx; cd $T/wtx; }
fresh; sed -i.bak 's/v1/v2/' java/j/Hello.java; rm java/j/Hello.java.bak; chk miss "a different Java source" "no cached plan"
start v2 $LL repl :headless && { [ "$(python3 $W/nrepl.py $PORT '(j.Hello/hi)')" = '"v2"' ] && ok "and lein compiles it" || bad "stale Java class"; stop; }
fresh; echo 'class Sneaky {}' > dev/Sneaky.java; chk miss "a .java elsewhere on javac's classpath" "outside :java-source-paths"
fresh; mkdir -p target/dev/classes/j 2>/dev/null; C=$(sed -n 's/^arg\t-Dclojure.compile.path=//p' $T/real.plan | sed "s|$T/wt2|$T/wtx|"); mkdir -p $C; echo junk > $C/Other.class; chk miss "other class files already in the compile directory" "holds other class files"
fresh; mv $T/cache/rel $T/rel.keep; cp -a $T/rel.keep $T/cache/rel; rm -rf $T/cache/rel/*/javac; chk miss "no recorded javac output" "no javac output"; rm -rf $T/cache/rel; mv $T/rel.keep $T/cache/rel
# an annotation processor option: nothing is recorded, so other worktrees run lein
cd $T/p; rm -rf target $T/cache; sub '["--release" "21"]' '["--release" "21" "-proc:full"]'
start proc $LL repl :headless && stop
ls -d $T/cache/rel/*/javac >/dev/null 2>&1 && bad "store made despite -proc" || ok "javac options with -proc: output not recorded"
restore
echo "FAIL=$FAIL"
