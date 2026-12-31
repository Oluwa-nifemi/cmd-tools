#!/bin/sh
# Repeatable tests for repl-tools. Uses a throwaway HOME, so the real registry
# is never touched, and stubs for the two helpers that live outside this repo.
set -u

TESTS="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO="$(dirname "$TESTS")"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/repl-tools-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
PIDS="$TMP/pids"
: > "$PIDS"
FAILURES=0

cleanup() {
    while read -r pid; do
        kill -KILL "-$pid" 2>/dev/null
        kill -KILL "$pid" 2>/dev/null
    done < "$PIDS"
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

export HOME="$TMP/home"
export REPL_FASTLEIN="$TMP/no-fastlein"
mkdir -p "$HOME" "$TMP/bin" "$TMP/stubs"
cp "$REPO/repl-lib.sh" "$REPO/startrepl" "$REPO/runrepl" "$REPO/killrepl" "$REPO"/repl_*.py "$TMP/bin/"
printf '#!/bin/sh\nPYTHONDONTWRITEBYTECODE=1 exec python3 "%s/clj_nrepl_eval.py" "$@"\n' "$TESTS" > "$TMP/stubs/clj-nrepl-eval"
printf '#!/bin/sh\nPYTHONDONTWRITEBYTECODE=1 exec python3 "%s/fake_lein.py" "$@"\n' "$TESTS" > "$TMP/stubs/lein"
chmod +x "$TMP/stubs/"*
export PATH="$TMP/stubs:$PATH"
unset ZED_CLOJURE_CIDER_NREPL ZED_CLOJURE_CIDER_NREPL_VERSION LEIN_HOME CLJ_CONFIG XDG_CONFIG_HOME NREPL_CONFIG_DIR CLJ_SPEED_LOG
cat > "$TMP/bin/aot-cache.sh" <<'EOF'
aot_jar_path() { printf '%s\n' "$1/.no-aot.jar"; }
EOF
CACHE="$HOME/.cache/zed-clojure-repl"
REGISTRY="$CACHE/registry.json"

ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; FAILURES=$((FAILURES + 1)); }
check() { # NAME command...
    name="$1"
    shift
    if "$@"; then ok "$name"; else fail "$name"; fi
}

# Runs "$@" with a hard time limit (macOS has no timeout(1)).
limit() {
    python3 -c 'import subprocess, sys
try:
    sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)' "$@"
}

# Calls a repl-lib.sh function in a fresh shell, as the scripts do.
lib() {
    limit 60 sh -c 'set -eu; SCRIPT_DIR="$1"; shift; . "$SCRIPT_DIR/repl-lib.sh"; "$@"' lib "$TMP/bin" "$@"
}

fake_repl() { # NAME [selfclient] -> sets FAKE_ROOT FAKE_PID FAKE_PORT
    FAKE_ROOT="$TMP/work/$1"
    mkdir -p "$FAKE_ROOT"
    rm -f "$TMP/$1.port"
    python3 "$TESTS/fake_repl.py" listen "$TMP/$1.port" ${2:+"$2"} >/dev/null 2>&1 &
    FAKE_PID=$!
    echo "$FAKE_PID" >> "$PIDS"
    tries=0
    while [ ! -f "$TMP/$1.port" ] && [ "$tries" -lt 100 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    FAKE_PORT="$(cat "$TMP/$1.port")"
    lib register_repl "$FAKE_ROOT" "$FAKE_PID" "$FAKE_PORT" "$TMP/$1.log" lein repl
}

connect_client() { # PORT
    python3 "$TESTS/fake_repl.py" client "$1" > "$TMP/client.out" 2>&1 &
    echo "$!" >> "$PIDS"
    tries=0
    while ! grep -q connected "$TMP/client.out" 2>/dev/null && [ "$tries" -lt 100 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
}

age_entry() { # ROOT
    python3 - "$REGISTRY" "$1" <<'PY'
import json, sys
path, root = sys.argv[1:]
registry = json.load(open(path))
registry["worktrees"][root]["last_used_at"] = 1
json.dump(registry, open(path, "w"))
PY
}

registered() { # ROOT
    python3 -c 'import json, sys; sys.exit(sys.argv[2] not in json.load(open(sys.argv[1]))["worktrees"])' "$REGISTRY" "$1"
}
running() { kill -0 "$1" 2>/dev/null && ! ps -o stat= -p "$1" | grep -q Z; }
gone() { ! running "$1"; }
survived() { running "$1" && registered "$2"; }
stopped() { gone "$1" && ! registered "$2"; }
logged() { grep -q "$1.*pid=$2.*$3" "$CACHE/evictions.log"; }

test_eviction() {
    fake_repl busy; busy_root="$FAKE_ROOT" busy_pid="$FAKE_PID" busy_port="$FAKE_PORT"
    fake_repl quiet; quiet_root="$FAKE_ROOT" quiet_pid="$FAKE_PID"
    connect_client "$busy_port"
    age_entry "$busy_root"
    age_entry "$quiet_root"
    lib prune_registry prune "" 2> "$TMP/prune.err"
    check "in-use REPL survives the idle limit" survived "$busy_pid" "$busy_root"
    check "idle unused REPL is stopped" stopped "$quiet_pid" "$quiet_root"
    check "the stop is written to evictions.log" logged "$quiet_root" "$quiet_pid" "idle for"
    check "the stop is reported on stderr" grep -q "stopped REPL for quiet" "$TMP/prune.err"

    fake_repl spare; spare_root="$FAKE_ROOT" spare_pid="$FAKE_PID"
    ZED_CLOJURE_MAX_REPLS=2 lib prune_registry reserve "$TMP/work/new" 2> "$TMP/prune.err"
    check "in-use REPL survives the cap although least recently used" survived "$busy_pid" "$busy_root"
    check "the cap stops an unused REPL" stopped "$spare_pid" "$spare_root"
    check "the cap stop is logged" logged "$spare_root" "$spare_pid" "REPL limit"

    ZED_CLOJURE_MAX_REPLS=1 lib prune_registry reserve "$TMP/work/new" 2> "$TMP/prune.err"
    check "nothing is stopped when everything is in use" survived "$busy_pid" "$busy_root"
    check "starting over the limit is announced" grep -q "starting another anyway" "$TMP/prune.err"

    fake_repl own selfclient; own_root="$FAKE_ROOT" own_pid="$FAKE_PID"
    sleep 1
    age_entry "$own_root"
    lib prune_registry prune "" 2>/dev/null
    check "a REPL's connection to itself (lein repl) is not use" stopped "$own_pid" "$own_root"

    fake_repl blind; blind_root="$FAKE_ROOT" blind_pid="$FAKE_PID"
    age_entry "$blind_root"
    mkdir -p "$TMP/badlsof"
    printf '#!/bin/sh\nexit 1\n' > "$TMP/badlsof/lsof"
    chmod +x "$TMP/badlsof/lsof"
    PATH="$TMP/badlsof:$PATH" ZED_CLOJURE_MAX_REPLS=1 lib prune_registry reserve "$TMP/work/new" 2>/dev/null
    check "a failing lsof means in use" survived "$blind_pid" "$blind_root"

    mkdir -p "$TMP/nolsof"
    for tool in sh python3 date mkdir dirname basename; do
        ln -sf "$(command -v $tool)" "$TMP/nolsof/$tool"
    done
    PATH="$TMP/nolsof" ZED_CLOJURE_MAX_REPLS=1 lib prune_registry reserve "$TMP/work/new" 2>/dev/null
    check "a missing lsof means in use" survived "$blind_pid" "$blind_root"
}

test_parallel() {
    rm -rf "$CACHE"
    fake_repl shared
    jobs=
    loop=1
    while [ "$loop" -le 20 ]; do
        limit 120 sh -c 'set -eu; SCRIPT_DIR="$1"; . "$SCRIPT_DIR/repl-lib.sh"
            for n in 1 2 3 4 5; do
                root="$2/work/p$3-$n"
                mkdir -p "$root" "$root-dead"
                register_repl "$root" "$4" "$5" log lein repl
                register_repl "$root-dead" 99999999 1 log lein repl
                touch_registry_entry "$root"
                prune_registry prune ""
            done' loop "$TMP/bin" "$TMP" "$loop" "$FAKE_PID" "$FAKE_PORT" 2>> "$TMP/parallel.err" &
        jobs="$jobs $!"
        loop=$((loop + 1))
    done
    status=0
    for job in $jobs; do
        wait "$job" || status=1
    done
    check "20 parallel register/touch/prune loops all succeed" [ "$status" -eq 0 ]
    check "no registry entry is lost, and dead ones are pruned" python3 - "$REGISTRY" "$TMP" <<'PY'
import json, sys
path, tmp = sys.argv[1:]
keys = set(json.load(open(path))["worktrees"])
wanted = {f"{tmp}/work/p{i}-{n}" for i in range(1, 21) for n in range(1, 6)} | {f"{tmp}/work/shared"}
print(f"     entries: {len(keys)}, lost: {len(wanted - keys)}, extra: {len(keys - wanted)}")
sys.exit(keys != wanted)
PY
    check "no temporary or corrupt files are left" test -z "$(ls "$CACHE" | grep -E 'tmp|corrupt')"
}

test_lock() {
    python3 -c 'import fcntl, sys, time
handle = open(sys.argv[1], "a")
fcntl.flock(handle, fcntl.LOCK_EX)
print("locked", flush=True)
time.sleep(3)' "$CACHE/registry.lock" > "$TMP/lock.out" &
    holder=$!
    tries=0
    while ! grep -q locked "$TMP/lock.out" 2>/dev/null && [ "$tries" -lt 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    lib touch_registry_entry "$TMP/work/shared"
    check "a registry write waits for flock on registry.lock" gone "$holder"
}

test_torn_registry() {
    rm -rf "$CACHE"
    mkdir -p "$CACHE" "$TMP/work/torn"
    printf '{"worktrees": {"/precious": {"pid": 1' > "$REGISTRY"
    lib register_repl "$TMP/work/torn" "$$" 1 log lein repl 2> "$TMP/torn.err"
    check "a torn registry is kept as .corrupt" grep -q precious "$CACHE"/registry.json.*.corrupt
    check "and reported" grep -q "moved it to" "$TMP/torn.err"
    check "and the new entry is written" registered "$TMP/work/torn"
    printf '[]' > "$REGISTRY"
    lib registry_port "$TMP/work/torn" > /dev/null 2> "$TMP/torn.err"
    check "a reader moves a malformed registry aside too" grep -q "moved it to" "$TMP/torn.err"
}

test_symlink() {
    rm -rf "$CACHE"
    fake_repl real
    ln -s "$TMP/work/real" "$TMP/work/link"
    python3 - "$REGISTRY" "$TMP/work/real" "$TMP/work/link" <<'PY'
import json, sys
path, real, link = sys.argv[1:]
registry = json.load(open(path))
registry["worktrees"] = {link: registry["worktrees"][real]}
json.dump(registry, open(path, "w"))
PY
    check "an entry under a symlinked spelling is found" \
        [ "$(lib registry_port "$TMP/work/real")" = "$FAKE_PORT" ]
    touch "$TMP/work/real/deps.edn"
    check "project roots are canonical" \
        [ "$(cd "$TMP/work/link" && lib require_project_root)" = "$TMP/work/real" ]
    (cd "$TMP/work/link" && limit 60 "$TMP/bin/killrepl" > "$TMP/kill.out" 2>&1)
    check "killrepl finds and stops it" gone "$FAKE_PID"
    check "and removes the entry" [ "$(lib registry_port "$TMP/work/real")" = "" ]
    check "and logs the stop" logged "work/real" "$FAKE_PID" killrepl
}

start_project() { # NAME MODE -> output in $TMP/NAME.out and .err
    mkdir -p "$TMP/work/$1"
    echo '(defproject demo "1")' > "$TMP/work/$1/project.clj"
    echo "$2" > "$TMP/work/$1/fake-mode"
    (cd "$TMP/work/$1" && ZED_CLOJURE_MAX_REPLS=20 ZED_CLOJURE_REPL_START_SECONDS=60 \
        limit 180 "$TMP/bin/startrepl" > "$TMP/$1.out" 2> "$TMP/$1.err")
    started=$?
    # A started REPL runs in its own process group; remember it for cleanup.
    python3 -c 'import json, sys
for entry in json.load(open(sys.argv[1]))["worktrees"].values():
    print(entry["pid"])' "$REGISTRY" >> "$PIDS" 2>/dev/null
    return "$started"
}
command_of() { # NAME
    python3 -c 'import json, sys; print(" ".join(json.load(open(sys.argv[1]))["worktrees"][sys.argv[2]]["project_cmd"]))' \
        "$REGISTRY" "$TMP/work/$1"
}

test_startup() {
    rm -rf "$CACHE"
    start_project broken fail
    check "a failing project makes startrepl fail" [ "$?" -ne 0 ]
    check "its exception is printed" grep -q "Syntax error compiling at (user.clj:2:1)" "$TMP/broken.err"
    check "and the root cause" grep -q "Unable to resolve symbol: undefined-thing" "$TMP/broken.err"
    check "without the stack frames" test "$(grep -c 'clojure.lang' "$TMP/broken.err")" -eq 0
    check "and the log path" grep -q "full log: $CACHE/logs/.*broken.log" "$TMP/broken.err"
    check "after one retry without cider-nrepl" test "$(grep -c 'retrying once without' "$TMP/broken.err")" -eq 1

    started_at="$(date +%s)"
    start_project baddep baddep
    check "an unresolvable dependency is printed" grep -q "Could not find artifact nope:nope" "$TMP/baddep.err"
    check "without waiting for the start timeout" [ $(($(date +%s) - started_at)) -lt 50 ]

    start_project slow slow
    check "a JVM slower than one probe is waited for" grep -q "nREPL ready" "$TMP/slow.out"
    check "cider-nrepl is injected for lein" sh -c 'case "$1" in *cider/cider-nrepl*0.50.2*) ;; *) exit 1 ;; esac' _ "$(command_of slow)"

    start_project nocider nocider
    check "a REPL starts even if cider-nrepl breaks it" grep -q "nREPL ready" "$TMP/nocider.out"
    check "and says so" grep -q "started without cider-nrepl" "$TMP/nocider.err"
    check "and records the plain command" [ "$(command_of nocider)" = "lein repl" ]

    ZED_CLOJURE_CIDER_NREPL=0 start_project off ""
    check "ZED_CLOJURE_CIDER_NREPL=0 leaves the command alone" [ "$(command_of off)" = "lein repl" ]
}

test_force() {
    rm -rf "$CACHE"
    start_project forced slow &
    starter=$!
    child="$CACHE/locks/$(printf '%s' "$TMP/work/forced" | tr -c 'A-Za-z0-9' _).lock/child_pid"
    tries=0
    while [ ! -s "$child" ] && [ "$tries" -lt 100 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    launched="$(cat "$child")"
    echo "$launched" >> "$PIDS"
    sleep 2
    (cd "$TMP/work/forced" && limit 60 "$TMP/bin/killrepl" --force > "$TMP/force.out" 2>&1)
    wait "$starter"
    sleep 4
    check "killrepl --force stops a startup" gone "$launched"
    check "and it is not retried without cider-nrepl" \
        test "$(grep -c 'retrying' "$TMP/forced.err")" -eq 0
    check "and the stop is logged" logged "work/forced" "$launched" "killrepl --force"
}

test_cider_command() {
    check "cider-nrepl command planning" env PYTHONDONTWRITEBYTECODE=1 python3 "$TESTS/test_cider.py" "$REPO" "$TMP/plan"
}

test_eviction
test_parallel
test_lock
test_torn_registry
test_symlink
test_startup
test_force
test_cider_command

echo "failures: $FAILURES"
[ "$FAILURES" -eq 0 ]
