#!/bin/bash
# install.sh DEST-DIR [JAVA_HOME]
# Installs the jar, a JDK AOT cache made on this machine, and a launcher DEST-DIR/clojure-lsp. JDK 25 or newer (tested: 27 on Linux).
# The cache only fits this exact JDK and jar file: run this script again after upgrading either. A cache that no longer fits is ignored, not an error.
# JVM flags for the server: env LSP_JAVA_FLAGS.
set -e
H=$(cd "$(dirname "$0")" && pwd -P); D=$1; [ -n "$D" ] || { echo "usage: $0 DEST-DIR [JAVA_HOME]"; exit 2; }
JH=${2:-${JAVA_HOME:-$(/usr/libexec/java_home 2>/dev/null || dirname "$(dirname "$(command -v java)")")}}
# the real home, which has the file "release"; /opt/homebrew/bin/java is only a link into it
JH=$("$JH/bin/java" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.home = //p'); J=$JH/bin/java; [ -x "$J" ] || { echo "no java found"; exit 1; }
FLAGS=${LSP_JAVA_FLAGS-}
q() { printf "'%s'" "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
"$J" $FLAGS -version 2>&1 | head -1
mkdir -p "$D"; D=$(cd "$D" && pwd -P); JAR=$H/clojure-lsp/cli/target/clojure-lsp-standalone.jar
[ -f "$JAR" ] || { echo "$JAR is missing, run build.sh first"; exit 1; }
# Only write what differs: macOS checks every new file again when it is first used.
put() { if cmp -s "$1" "$2"; then rm -f "$1"; else mv -f "$1" "$2"; fi; }
cmp -s "$JAR" "$D/clojure-lsp-standalone.jar" || { cp "$JAR" "$D/clojure-lsp-standalone.jar.new"; put "$D/clojure-lsp-standalone.jar.new" "$D/clojure-lsp-standalone.jar"; rm -f "$D/clojure-lsp.aot"*; }
# The scanner reads most files of the libraries in a first analysis instead of the JVM. It is built here from its sources, which
# patches/clojure-lsp.patch adds to the submodule. cargo downloads the libraries pinned in Cargo.lock. Without cargo, or if that fails, the JVM does that work, slower and with the same results.
DS=$H/clojure-lsp/depscan
if [ -d "$DS" ] && [ "$SCANNER" != off ]; then
  SRC=$(cd "$DS" && find . -type f ! -path './target/*' -exec cksum {} + | sort | cksum)
  if [ -x "$D/depscan" ] && [ "$SRC" = "$(cat "$D/depscan.src" 2>/dev/null)" ]; then echo "keeping the scanner"
  elif ! command -v cargo > /dev/null; then echo "no cargo (brew install rust): going on without the scanner, a first analysis is slower"; rm -f "$D/depscan" "$D/depscan.src"
  elif (cd "$DS" && cargo build --release --locked) > "$D/depscan-build.log" 2>&1 && { "$DS/target/release/depscan" 2> /dev/null; [ $? = 2 ]; }; then  # without arguments it says how to use it and exits with 2
    cp "$DS/target/release/depscan" "$D/depscan.new"; put "$D/depscan.new" "$D/depscan"; echo "$SRC" > "$D/depscan.src"; rm -rf "$DS/target" "$D/depscan-build.log"; echo "built the scanner"
  else echo "the scanner can't be built, going on without it: $D/depscan-build.log"; rm -f "$D/depscan" "$D/depscan.src"; fi
elif [ "$SCANNER" = off ]; then rm -f "$D/depscan" "$D/depscan.src"; fi
[ ! -x "$D/depscan" ] || export CLOJURE_LSP_DEPSCAN=$D/depscan
AOT=1; "$J" -XX:AOTMode=auto -version > /dev/null 2>&1 || { AOT=; echo "This java is older than 25 and has no AOT cache: installing without it, starts are slower. Install JDK 25 or newer and run this again."; }
if [ -n "$AOT" ] && [ -s "$D/clojure-lsp.aot" ] && cmp -s "$JH/release" "$D/clojure-lsp.jdk" && grep -qxF "FLAGS=$(q "$FLAGS")" "$D/clojure-lsp" 2>/dev/null; then
  echo "jar, JDK and flags are the same: keeping the AOT cache"; AOT=
fi
if [ -n "$AOT" ]; then
rm -f "$D/clojure-lsp.aot"*
# A project to train on, with its own caches: the sources of clojure-lsp, which are in the jar, so that the JVM sees code of real size and kind.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; T=$(cd "$T" && pwd -P); mkdir -p "$T/p/src/a" "$T/p/.lsp" "$T/p/.clj-kondo/hooks"; export XDG_CACHE_HOME="$T/xdg" XDG_CONFIG_HOME="$T/config"
echo '(defproject a "0")' > "$T/p/project.clj"
printf '{:project-specs [{:project-path "project.clj" :classpath-cmd ["echo" "src:%s"]}] :source-paths ["src"]}' "$D/clojure-lsp-standalone.jar" > "$T/p/.lsp/config.edn"
(cd "$T/p/src" && "$JH/bin/jar" xf "$D/clojure-lsp-standalone.jar" clojure_lsp)
find "$T/p/src/clojure_lsp" -type f ! -name '*.clj' -exec rm -f {} +
echo '{:hooks {:analyze-call {a.util/with-it hooks.it/with-it a.util/defschema hooks.it/defn-with-schema} :macroexpand {a.util/twice hooks.it/twice}}}' > "$T/p/.clj-kondo/config.edn"
cat > "$T/p/.clj-kondo/hooks/it.clj" <<'E'
(ns hooks.it (:require [clj-kondo.hooks-api :as api] [clojure.string :as str]))
(defn- doc-and-args [children]
  (loop [[x & more :as xs] children found []]
    (cond (nil? xs) [found nil]
          (api/vector-node? x) [found xs]
          (or (api/string-node? x) (api/map-node? x) (api/keyword-node? x)) (recur more (conj found x))
          :else [found xs])))
(defn- plain-args [args]
  (api/vector-node
   (into [] (comp (partition-by #(= :- (when (api/keyword-node? %) (api/sexpr %)))) cat (remove #(and (api/keyword-node? %) (= :- (api/sexpr %)))))
         (:children args))))
(defn defn-with-schema [{:keys [node]}]
  (let [[_ fn-name & more] (:children node)
        [found [args & body]] (doc-and-args more)]
    (when (str/blank? (str (api/sexpr fn-name)))
      (api/reg-finding! (assoc (meta fn-name) :message "no name" :type :hooks/no-name)))
    {:node (with-meta (api/list-node (list* (api/token-node 'defn) fn-name (concat (filter api/string-node? found) [(plain-args args)] body))) (meta node))}))
(defn with-it [{:keys [node]}]
  (let [[b & body] (rest (:children node))]
    {:node (with-meta (api/list-node (list* (api/token-node 'let) b body)) (meta node))}))
(defmacro twice [& body] `(do ~@body ~@body))
E
{ cat <<'E'
(ns a.util "Doc." (:require [clojure.string :as str] [clojure.set :as set] [clojure-lsp.shared :as shared]))
(set! *warn-on-reflection* true)
(defmacro defschema [name & more] `(defn ~name ~@more))
(defmacro with-it [b & body] `(let ~b ~@body))
(defmacro twice [& body] `(do ~@body ~@body))
(defprotocol P (go [this]))
(defmulti mm :type)
E
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do cat <<E
(defschema f$i :- :string
  "Doc of this one."
  [x :- [:map [:a :int] [:b {:optional true} [:maybe ::b]]] {:keys [a b] :as opts} & more]
  (with-it [y (some-> x :a str) {::keys [c d]} opts]
    (when-let [z (and (seq more) (first more))]
      (twice (println (str/join "," [y z a b]) (set/union c d))))
    (cond-> {:a a :b/c b} (= 1 c) (assoc :d (shared/uri->filename y)) y (update :e #(inc (or % $i))))))
(defmethod mm :a$i [m] (with-it [x (f$i m {} 1)] (go x) (try (reduce + (map :n x)) (catch Exception e (throw (ex-info "no" {:m m} e))))))
E
done; } > "$T/p/src/a/util.clj"
FILES=src/a/util.clj,src/clojure_lsp/dep_graph.clj,src/clojure_lsp/feature/hover.clj,src/clojure_lsp/handlers.clj,src/clojure_lsp/shared.clj
if [ "${TRAIN:-warm}" = warm ]; then echo "analyzing the training project"; bash "$H/lsp-train.sh" "$T/p" src/a/util.clj 4 25 "$J" -Xmx3g -jar "$D/clojure-lsp-standalone.jar" > "$T/log" 2>&1 || true; fi
echo "recording its first analysis and a session on it"; : > "$T/log2"; OUT=$T/log2 bash "$H/lsp-train.sh" "$T/p" "$FILES" 25 6 "$J" $FLAGS -Dclojure-lsp.warm-up=false -XX:AOTCacheOutput="$D/clojure-lsp.aot" -Xmx3g -jar "$D/clojure-lsp-standalone.jar" > "$T/log2" 2>&1 || true
for i in $(seq 60); do [ -s "$D/clojure-lsp.aot" ] && break; sleep 2; done
[ -s "$D/clojure-lsp.aot" ] || { echo "no AOT cache was written:"; tail -5 "$T/log2"; exit 1; }
fi
cp "$JH/release" "$D/clojure-lsp.jdk.new" 2>/dev/null || : > "$D/clojure-lsp.jdk.new"; put "$D/clojure-lsp.jdk.new" "$D/clojure-lsp.jdk"
{ echo '#!/bin/sh'
  echo '# clojure-lsp launcher: JVM with a JDK AOT cache when it fits this JDK and jar, plain JVM otherwise.'
  echo '# Starts no other process than java (except detached auto-repair on JDK/AOT mismatch) and prints nothing.'
  echo "D=$(q "$D")"
  echo "JH=$(q "$JH")"
  echo "FLAGS=$(q "$FLAGS")"
  echo "REPAIR=$(q "$H/auto-repair.sh")"
  cat <<'E'
J=$D/clojure-lsp-standalone.jar; A=$D/clojure-lsp.aot
# 2 GB of heap are enough for the first analysis of about 2700 files. Whoever sets the heap in one of these variables decides.
case " $FLAGS $JAVA_TOOL_OPTIONS $JDK_JAVA_OPTIONS $_JAVA_OPTIONS " in
  *-Xmx*|*-XX:MaxHeapSize=*|*-XX:MaxRAM*) HEAP= ;;
  *) HEAP=-Xmx2g ;;
esac
# Collect garbage more often rather than let the heap grow: a first analysis then needs about 30% less memory.
case " $FLAGS $JAVA_TOOL_OPTIONS $JDK_JAVA_OPTIONS $_JAVA_OPTIONS " in
  *-XX:GCTimeRatio=*) ;;
  *) HEAP="$HEAP -XX:GCTimeRatio=4" ;;
esac
# Nothing to analyze when this project has our cache: a small young generation then saves about 170 MB. A first analysis keeps the larger one.
# Editors start the server in the project folder; if not, nothing changes.
LOCAL_DB=false
if [ -e .lsp/.cache/db.store ]; then
  LOCAL_DB=true
  case " $FLAGS $JAVA_TOOL_OPTIONS $JDK_JAVA_OPTIONS $_JAVA_OPTIONS " in
    *NewSize*|*-Xmn*|*-XX:+Use*GC*) ;;
    *) HEAP="$HEAP -XX:MaxNewSize=64m" ;;
  esac
  # and it is read while the program is still loading
  case "$*" in ""|listen) HEAP="$HEAP -Dclojure-lsp.prefetch=true" ;; esac
fi
# only started when there are libraries to analyze
DEPSCAN=false
if [ -x "$D/depscan" ] && [ -z "$CLOJURE_LSP_DEPSCAN" ]; then export CLOJURE_LSP_DEPSCAN="$D/depscan"; fi
if [ "$CLOJURE_LSP_DEPSCAN" = off ]; then unset CLOJURE_LSP_DEPSCAN; fi
if [ -n "${CLOJURE_LSP_DEPSCAN:-}" ]; then DEPSCAN=true; fi
content() { C=; while IFS= read -r L || [ -n "$L" ]; do C="$C$L|"; done < "$1"; }
log_lsp_start() {
  case "$*" in ""|listen) ;; *) return 0 ;; esac
  _log="${CLJ_SPEED_LOG:-$HOME/.cache/clj-speed/starts.jsonl}"
  _dir="${_log%/*}"
  [ -d "$_dir" ] || mkdir -p "$_dir" 2>/dev/null || return 0
  _ts="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "")"
  _wt="$(pwd -P 2>/dev/null || pwd)"
  printf '{"ts":"%s","tool":"lsp","worktree":"%s","ok":true,"fast_path":%s,"mode":"%s","local_db":%s,"depscan":%s,"reason":"%s"}\n' \
    "$_ts" "$_wt" "$FAST_PATH" "$LSP_MODE" "$LOCAL_DB" "$DEPSCAN" "$LSP_REASON" >> "$_log" 2>/dev/null || true
}
trigger_repair() {
  case "$*" in ""|listen) ;; *) return 0 ;; esac
  [ -z "${CLOJURE_LSP_NO_AUTO_REPAIR:-}" ] || return 0
  [ -x "$REPAIR" ] || return 0
  nohup "$REPAIR" "$D" "$LSP_REASON" </dev/null >/dev/null 2>&1 &
}
if [ ! -x "$JH/bin/java" ]; then
  # that JDK is gone, e.g. upgraded by Homebrew: use whatever java there is, without the cache
  FAST_PATH=false; LSP_MODE=plain-jvm; LSP_REASON=jdk_missing
  log_lsp_start "$@"
  trigger_repair "$@"
  if [ -n "$JAVA_HOME" ] && [ -x "$JAVA_HOME/bin/java" ]; then exec "$JAVA_HOME/bin/java" $HEAP -jar "$J" "$@"; fi
  exec java $HEAP -jar "$J" "$@"
fi
if [ -s "$A" ] && [ -r "$JH/release" ] && ! [ "$J" -nt "$A" ]; then
  content "$JH/release"; now=$C; content "$D/clojure-lsp.jdk"
  # AOTMode=auto: the JVM checks the cache too, also against the jar, and goes on without it if it does not fit.
  # -Xlog:disable: JVM log lines would go to stdout and corrupt the LSP stream.
  if [ "$now" = "$C" ]; then
    FAST_PATH=true; LSP_MODE=aot; LSP_REASON=""
    log_lsp_start "$@"
    exec "$JH/bin/java" $HEAP $FLAGS -Xlog:disable -XX:AOTMode=auto -XX:AOTCache="$A" -jar "$J" "$@"
  fi
  FAST_PATH=false; LSP_MODE=plain-jvm; LSP_REASON=jdk_mismatch
else
  FAST_PATH=false; LSP_MODE=plain-jvm; LSP_REASON=aot_missing
fi
log_lsp_start "$@"
trigger_repair "$@"
exec "$JH/bin/java" $HEAP $FLAGS -Xlog:disable -jar "$J" "$@"
E
} > "$D/clojure-lsp.new"
chmod +x "$D/clojure-lsp.new"; put "$D/clojure-lsp.new" "$D/clojure-lsp"; unset XDG_CACHE_HOME XDG_CONFIG_HOME; "$D/clojure-lsp" --version; ls -la "$D"
echo "Put $D first on PATH. The heap is at most 2 GB, unless JAVA_TOOL_OPTIONS says otherwise, e.g. -Xmx4g."
