#!/bin/sh

set -eu

. "$SCRIPT_DIR/aot-cache.sh"
# The Python snippets below import repl_registry.py from here.
export REPL_LIB_DIR="$SCRIPT_DIR"

REPL_CACHE_DIR="${HOME}/.cache/zed-clojure-repl"
REPL_REGISTRY="${REPL_CACHE_DIR}/registry.json"
REPL_LOCK_DIR="${REPL_CACHE_DIR}/locks"
# One line per REPL these tools stop: time, worktree, pid, reason.
REPL_EVICTION_LOG="${REPL_CACHE_DIR}/evictions.log"
# Starts Leiningen projects from a prebuilt image of the loaded code. Optional:
# without it, startrepl uses lein.
REPL_FASTLEIN="${REPL_FASTLEIN:-$HOME/.local/share/fastlein/fastlein}"
REPL_START_TIMEOUT="${ZED_CLOJURE_REPL_START_SECONDS:-240}"
REPL_EVAL_TIMEOUT=10
# How long a caller waits on another process's startup lock before failing,
# and how long an ownerless lock (starter died before writing its PID) may
# exist before we treat it as abandoned.
REPL_LOCK_WAIT_TIMEOUT="${ZED_CLOJURE_REPL_LOCK_WAIT_SECONDS:-$REPL_START_TIMEOUT}"
REPL_EMPTY_LOCK_GRACE="${ZED_CLOJURE_REPL_EMPTY_LOCK_GRACE_SECONDS:-2}"
REPL_MAX="${ZED_CLOJURE_MAX_REPLS:-3}"
REPL_IDLE_TIMEOUT="${ZED_CLOJURE_REPL_IDLE_SECONDS:-86400}"

# Stops REPLs that should no longer hold memory: the worktree folder is gone,
# or it has been idle past REPL_IDLE_TIMEOUT. Dead entries are dropped. With
# MODE=reserve it also evicts least-recently-used REPLs until one more fits
# under REPL_MAX, matching enforce_limit in the editor. A REPL serving an app
# on a non-loopback port, or with a client connected to its nREPL port, is never
# stopped for idleness or the cap, and KEEP (the worktree being used right now)
# is never stopped for idleness. When nothing can be evicted the new REPL starts
# anyway, over the limit.
prune_registry() {
    python3 - "$REPL_REGISTRY" "${1:-prune}" "${2:-}" "$REPL_MAX" "$REPL_IDLE_TIMEOUT" "$REPL_EVICTION_LOG" <<'PY'
import os
import signal
import socket
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry

path, mode, keep, max_repls, idle_timeout, eviction_log = sys.argv[1:]
try:
    max_repls = max(int(max_repls), 1)
except ValueError:
    max_repls = 3
idle_timeout = int(idle_timeout)

entries = repl_registry.load(path)["worktrees"]
hook = os.path.expanduser("~/.config/zed-clojure/on-repl-evicted")


def port_answers(port):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), 0.25):
            return True
    except ConnectionRefusedError:
        return False
    except OSError:
        return True


def alive(entry):
    try:
        os.kill(int(entry["pid"]), 0)
    except (KeyError, OSError, TypeError, ValueError):
        return False
    return port_answers(entry.get("port", 0))


def serves_app(entry):
    # nREPL binds loopback; a dev system's HTTP server binds all interfaces.
    try:
        output = subprocess.run(
            ["lsof", "-nP", "-a", "-g", str(os.getpgid(int(entry["pid"]))),
             "-iTCP", "-sTCP:LISTEN", "-Fn"],
            capture_output=True, text=True, timeout=5,
        ).stdout
    except (OSError, subprocess.SubprocessError, ValueError):
        return True
    names = [line[1:] for line in output.splitlines() if line.startswith("n")]
    return any(not name.startswith(("127.0.0.1:", "[::1]:", "localhost:")) for name in names)


def process_group(pid):
    try:
        return os.getpgid(pid)
    except OSError:
        return None


def client_connections(port, repl_group):
    """Outside clients connected to PORT, or None if lsof cannot tell.

    The REPL's own processes do not count: `lein repl` keeps its terminal
    client connected to its own server for as long as it runs.
    """
    try:
        result = subprocess.run(
            ["lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN,ESTABLISHED", "-Fpn"],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    listening = False
    accepted = set()
    client_pids = {}
    pid = None
    for line in result.stdout.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        if not line.startswith("n"):
            continue
        local, arrow, remote = line[1:].partition("->")
        if local.rsplit(":", 1)[-1] == str(port):
            if arrow:
                accepted.add(remote)
            else:
                listening = True
        elif remote.rsplit(":", 1)[-1] == str(port):
            client_pids[local] = pid  # the client's end of a connection
    # The REPL answered a probe, so an lsof that shows no listener is blind.
    if not listening:
        return None
    return {
        client for client in accepted
        if client not in client_pids or process_group(client_pids[client]) != repl_group
    }


def in_use(entry):
    try:
        port = int(entry["port"])
        group = os.getpgid(int(entry["pid"]))
    except (KeyError, OSError, TypeError, ValueError):
        return True
    first = client_connections(port, group)
    if first is None:
        return True
    if not first:
        return False
    # Our own readiness probes (port_answers here or in a concurrent script)
    # close at once. Only a connection that is still there later is a client.
    time.sleep(0.3)
    second = client_connections(port, group)
    return second is None or bool(first & second)


def unchanged(worktree, entry):
    """False if the REPL was replaced or used since the snapshot."""
    current = repl_registry.load(path)["worktrees"].get(worktree, {})
    return all(current.get(key) == entry.get(key) for key in ("pid", "last_used_at"))


def record_stop(worktree, pid, reason):
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    try:
        os.makedirs(os.path.dirname(eviction_log), exist_ok=True)
        with open(eviction_log, "a") as handle:
            handle.write(f"{stamp}\t{worktree}\tpid={pid}\t{reason}\n")
    except OSError as error:
        print(f"repl-tools: cannot write {eviction_log}: {error}", file=sys.stderr)


def stop(worktree, entry, reason):
    pid = int(entry["pid"])
    try:
        group = os.getpgid(pid)
        os.killpg(group, signal.SIGTERM)
        for _ in range(20):
            time.sleep(0.1)
            os.killpg(group, 0)
        os.killpg(group, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    # Only our own discovery file: a new REPL may have written one since.
    port_file = os.path.join(worktree, ".nrepl-port")
    try:
        with open(port_file) as handle:
            ours = handle.read().strip() == str(entry.get("port"))
        if ours:
            os.remove(port_file)
    except OSError:
        pass
    repl_registry.forget(path, worktree, entry.get("pid"))
    name = worktree.rstrip("/").rsplit("/", 1)[-1]
    print(f"stopped REPL for {name} (pid {pid}): {reason}", file=sys.stderr)
    record_stop(worktree, pid, reason)
    if os.access(hook, os.X_OK):
        subprocess.Popen([hook, "evicted", worktree], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)


now = time.time()
live = {}
for worktree, entry in entries.items():
    if not alive(entry):
        repl_registry.forget(path, worktree, entry.get("pid"))
        continue
    if not os.path.isdir(worktree):
        stop(worktree, entry, "worktree folder was deleted")
        continue
    idle = now - entry.get("last_used_at", 0)
    kept = bool(keep) and repl_registry.same_dir(worktree, keep)
    if (not kept and idle > idle_timeout and not serves_app(entry)
            and not in_use(entry) and unchanged(worktree, entry)):
        stop(worktree, entry, f"idle for {int(idle // 3600)}h")
        continue
    live[worktree] = entry

if mode == "reserve":
    candidates = sorted(
        (item for item in live.items()
         if not (keep and repl_registry.same_dir(item[0], keep)) and not serves_app(item[1])),
        key=lambda item: item[1].get("last_used_at", 0),
    )
    while len(live) >= max_repls and candidates:
        worktree, entry = candidates.pop(0)
        if in_use(entry) or not unchanged(worktree, entry):
            continue
        stop(worktree, entry, f"at the {max_repls}-REPL limit, least recently used")
        del live[worktree]
    if len(live) >= max_repls:
        print(
            f"repl-tools: {len(live)} REPLs are running (limit {max_repls}) and none "
            "can be stopped (in use or serving an app); starting another anyway",
            file=sys.stderr,
        )

PY
}

# The project root as a canonical real path, which is the registry key.
resolve_project_root() {
    found="$(find_project_root)"
    if [ -n "$found" ]; then
        (CDPATH= cd -- "$found" && pwd -P)
    fi
}

find_project_root() {
    root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$root" ]; then
        printf '%s\n' "$root"
        return
    fi

    current="$(pwd)"
    while [ "$current" != "/" ]; do
        for marker in project.clj deps.edn bb.edn shadow-cljs.edn build.clj; do
            if [ -f "$current/$marker" ]; then
                printf '%s\n' "$current"
                return
            fi
        done
        current="$(dirname "$current")"
    done
}

require_project_root() {
    root="$(resolve_project_root)"
    if [ -z "$root" ]; then
        echo "No Git or Clojure project root found from $(pwd)." >&2
        exit 1
    fi
    printf '%s\n' "$root"
}

# Absolute worktree path of the registered REPL whose process group holds
# APP_PORT, or empty. The registry stores the shell wrapper pid; the JVM that
# binds the port is its child in the same process group, so compare groups.
registry_worktree_for_app_port() {
    python3 - "$REPL_REGISTRY" "$1" <<'PY'
import os
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry

path, app_port = sys.argv[1:]
registry = repl_registry.load(path)


def pgid(pid):
    try:
        return subprocess.run(
            ["ps", "-o", "pgid=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=5,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


try:
    listing = subprocess.run(
        ["lsof", "-nP", f"-iTCP:{app_port}", "-sTCP:LISTEN"],
        capture_output=True,
        text=True,
        timeout=5,
    ).stdout.splitlines()[1:]
except (OSError, subprocess.SubprocessError):
    raise SystemExit(0)

holders = set()
for row in listing:
    parts = row.split()
    if len(parts) > 1 and parts[1].isdigit():
        group = pgid(parts[1])
        if group:
            holders.add(group)

for worktree, entry in registry.get("worktrees", {}).items():
    pid = entry.get("pid")
    if pid is None:
        continue
    try:
        os.kill(int(pid), 0)
    except OSError:
        continue
    if pgid(pid) in holders:
        print(worktree)
        break
PY
}

registry_port() {
    python3 - "$REPL_REGISTRY" "$1" <<'PY'
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry

path, root = sys.argv[1:]
entries = repl_registry.load(path)["worktrees"]


def port_answers(port):
    # A live process with a dead port is a phantom: it keeps its registry slot
    # and can never be reached. Check both, cheaply.
    import socket
    try:
        with socket.create_connection(("127.0.0.1", int(port)), 0.25):
            return True
    except ConnectionRefusedError:
        return False
    except OSError:
        return True


live = {}
for worktree, entry in entries.items():
    try:
        os.kill(int(entry["pid"]), 0)
        if not port_answers(entry.get("port", 0)):
            raise ConnectionRefusedError
    except (KeyError, OSError, TypeError, ValueError):
        repl_registry.forget(path, worktree, entry.get("pid"))
        continue
    live[worktree] = entry

entry = live.get(repl_registry.find_key(live, root))
if entry:
    try:
        print(int(entry["port"]))
    except (KeyError, TypeError, ValueError):
        print(f"runrepl: registry entry for {root} has no valid port", file=sys.stderr)
        raise SystemExit(2)
PY
}

touch_registry_entry() {
    python3 - "$REPL_REGISTRY" "$1" <<'PY'
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry
import time

path, root = sys.argv[1:]


def touch(entries):
    key = repl_registry.find_key(entries, root)
    if key is None:
        return False
    entries[key]["last_used_at"] = int(time.time())
    return True


repl_registry.update(path, touch)
PY
}

project_command() {
    root="$1"
    if [ -f "$root/project.clj" ]; then
        printf '%s\n' lein repl
    elif [ -f "$root/deps.edn" ]; then
        printf '%s\n' clojure -M:dev:nrepl
    elif [ -f "$root/bb.edn" ]; then
        printf '%s\n' bb nrepl-server
    elif [ -f "$root/shadow-cljs.edn" ]; then
        printf '%s\n' npx shadow-cljs server
    else
        printf '%s\n' lein repl
    fi
}

log_path_for() {
    python3 - "$REPL_CACHE_DIR" "$1" <<'PY'
import os
import sys

cache_dir, worktree = sys.argv[1:]
sanitized = "".join(character if character.isascii() and character.isalnum() else "_" for character in worktree)
print(os.path.join(cache_dir, "logs", f"{sanitized}.log"))
PY
}

lock_path_for() {
    python3 - "$REPL_LOCK_DIR" "$1" <<'PY'
import os
import sys

lock_dir, worktree = sys.argv[1:]
sanitized = "".join(character if character.isascii() and character.isalnum() else "_" for character in worktree)
print(os.path.join(lock_dir, f"{sanitized}.lock"))
PY
}

remove_lock() {
    rm -f "$1/pid" "$1/child_pid"
    rmdir "$1" 2>/dev/null || true
}

# 2: the project command failed, 3: it exited, 0: still starting.
startup_state() {
    # Leiningen can keep its launcher alive after the project JVM fails.
    if grep -q 'Subprocess failed (exit code:' "$2" 2>/dev/null; then
        return 2
    fi
    # Leiningen 2.13 prints this and then never exits.
    if grep -q '^Could not resolve dependencies' "$2" 2>/dev/null; then
        return 2
    fi
    # The launcher writes this line when the project command exits. Its
    # `tail` stays alive, so the process group alone never shows the exit.
    if grep -q '^zed-nrepl: REPL process exited' "$2" 2>/dev/null; then
        return 3
    fi
    kill -0 "$1" 2>/dev/null || return 3
}

wait_for_port() {
    root="$1"
    log_path="$2"
    pid="$3"
    deadline="$4"
    while [ "$(date +%s)" -lt "$deadline" ]; do
        port="$(python3 - "$root" "$log_path" <<'PY'
import os
import re
import sys

root, log_path = sys.argv[1:]
port_path = os.path.join(root, ".nrepl-port")
try:
    with open(port_path) as handle:
        port = int(handle.read().strip())
        if 0 < port <= 65535:
            print(port)
            raise SystemExit
except (OSError, ValueError):
    pass

try:
    with open(log_path) as handle:
        for line in handle:
            match = re.match(r"nREPL server started on port ([0-9]+)", line)
            if match:
                print(match.group(1))
                raise SystemExit
except OSError:
    pass
PY
)"
        if [ -n "$port" ]; then
            printf '%s\n' "$port"
            return 0
        fi
        startup_state "$pid" "$log_path" || return $?
        sleep 1
    done
    return 1
}

# For stops made from shell; prune_registry writes the same format itself.
log_stop() {
    echo "stopped REPL for $(basename "$1") (pid $2): $3" >&2
    mkdir -p "$REPL_CACHE_DIR"
    printf '%s\t%s\tpid=%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" \
        >> "$REPL_EVICTION_LOG" || true
}

stop_repl_process() {
    pid="$1"
    log_stop "$2" "$pid" "$3"
    # The launcher creates a new session, so its PID is also its process-group
    # ID. Kill the group to avoid leaving Leiningen and its children behind.
    kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    tries=0
    while kill -0 "-$pid" 2>/dev/null && [ "$tries" -lt 5 ]; do
        sleep 1
        tries=$((tries + 1))
    done
    kill -KILL "-$pid" 2>/dev/null || true
}

print_startup_failure() {
    echo "runrepl: full log: $1" >&2
    PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/repl_startup.py" excerpt "$1" >&2         || tail -n 20 "$1" >&2 || true
}

repl_accepts_evaluation() {
    port="$1"
    timeout="$2"
    # A TCP listener is not sufficient proof of readiness. Bound the probe so
    # a temporary or wedged nREPL cannot block startrepl indefinitely.
    python3 - "$port" "$timeout" <<'PY'
import subprocess
import sys

try:
    result = subprocess.run(
        ["clj-nrepl-eval", "-p", sys.argv[1], "nil"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=int(sys.argv[2]),
    )
except (OSError, subprocess.TimeoutExpired):
    raise SystemExit(1)
raise SystemExit(result.returncode)
PY
}

register_repl() {
    root="$1"
    pid="$2"
    port="$3"
    log_path="$4"
    shift 4
    python3 - "$REPL_REGISTRY" "$root" "$pid" "$port" "$log_path" "$@" <<'PY'
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry
import time

path, root, pid, port, log_path, *project_cmd = sys.argv[1:]
root = repl_registry.canonical(root)
timestamp = int(time.time())


def running(entry):
    try:
        os.kill(int(entry["pid"]), 0)
    except (KeyError, OSError, TypeError, ValueError):
        return False
    return True


def register(entries):
    # Drop stale spellings of this directory. A live one stays tracked.
    for key in list(entries):
        if key != root and repl_registry.same_dir(key, root) and not running(entries[key]):
            del entries[key]
    entries[root] = {
        "pid": int(pid),
        "port": int(port),
        "log_path": log_path,
        "started_at": timestamp,
        "last_used_at": timestamp,
        "project_cmd": project_cmd,
    }
    return True


repl_registry.update(path, register)
PY
}

# Resolve a 1-based index from the `repls` listing to an absolute worktree
# path. The ordering mirrors `repls`: live entries sorted by last_used_at
# descending, so index 1 is always the most-recently-used REPL.
resolve_worktree_by_index() {
    python3 - "$REPL_REGISTRY" "$1" <<'PY'
import os
import socket
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.environ["REPL_LIB_DIR"])
import repl_registry

path, index_str = sys.argv[1:]
try:
    index = int(index_str)
except ValueError:
    print(f"killrepl: '{index_str}' is not a number", file=sys.stderr)
    raise SystemExit(1)

registry = repl_registry.load(path)

def port_answers(port):
    try:
        with socket.create_connection(("127.0.0.1", int(port)), 0.25):
            return True
    except ConnectionRefusedError:
        return False
    except OSError:
        return True

entries = registry.get("worktrees", {})
live = {}
for worktree, entry in entries.items():
    try:
        os.kill(int(entry["pid"]), 0)
        if not port_answers(entry.get("port", 0)):
            continue
    except (KeyError, OSError, TypeError, ValueError):
        continue
    live[worktree] = entry

if not live:
    print("No REPLs running.", file=sys.stderr)
    raise SystemExit(1)

ordered = sorted(live.items(), key=lambda item: -item[1]["last_used_at"])
if index < 1 or index > len(ordered):
    print(f"No REPL at index {index}. {len(ordered)} running.", file=sys.stderr)
    raise SystemExit(1)

print(ordered[index - 1][0])
PY
}

start_repl() {
    root="$1"
    prune_registry prune "$root"
    existing_port="$(registry_port "$root")"
    if [ -n "$existing_port" ]; then
        printf '%s\n' "$existing_port"
        return 0
    fi

    lock_path="$(lock_path_for "$root")"
    mkdir -p "$REPL_LOCK_DIR"
    announced_wait=false
    wait_started="$(date +%s)"
    ownerless_since=
    while ! mkdir "$lock_path" 2>/dev/null; do
        now="$(date +%s)"
        lock_pid="$(cat "$lock_path/pid" 2>/dev/null || true)"
        if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
            remove_lock "$lock_path"
            continue
        fi
        # The owner writes its PID right after mkdir. A lock that stays empty
        # past the grace period belongs to a starter that died in between.
        # rmdir only succeeds on an empty directory, so a late PID write wins.
        if [ -z "$lock_pid" ]; then
            ownerless_since="${ownerless_since:-$now}"
            if [ $((now - ownerless_since)) -ge "$REPL_EMPTY_LOCK_GRACE" ]; then
                rmdir "$lock_path" 2>/dev/null || true
                ownerless_since=
                continue
            fi
        else
            ownerless_since=
        fi
        # A live owner may be a slow but valid startup in another terminal, so
        # never kill it here. Fail with enough detail to run killrepl instead.
        if [ $((now - wait_started)) -ge "$REPL_LOCK_WAIT_TIMEOUT" ]; then
            echo "runrepl: timed out after ${REPL_LOCK_WAIT_TIMEOUT}s waiting for REPL startup lock for $root; lock=$lock_path owner-pid=${lock_pid:-unknown}. Run 'killrepl --force' to stop that startup." >&2
            return 1
        fi
        if [ "$announced_wait" = false ]; then
            echo "waiting for another process to start REPL for $(basename "$root")" >&2
            announced_wait=true
        fi
        sleep 1
        existing_port="$(registry_port "$root")"
        if [ -n "$existing_port" ]; then
            printf '%s\n' "$existing_port"
            return 0
        fi
    done

    cleanup_lock() {
        remove_lock "$lock_path"
    }
    trap cleanup_lock EXIT HUP INT TERM
    printf '%s\n' "$$" > "$lock_path/pid"

    existing_port="$(registry_port "$root")"
    if [ -n "$existing_port" ]; then
        printf '%s\n' "$existing_port"
        return 0
    fi

    # A hard shutdown leaves Leiningen's discovery file behind. It names the
    # previous JVM's port, so reading it during this launch can race the new
    # JVM and make us evaluate a server that no longer exists. The registry
    # check above proved no live REPL owns this worktree, so this file is stale.
    rm -f "$root/.nrepl-port"
    if ! command -v clj-nrepl-eval >/dev/null 2>&1; then
        echo "runrepl: clj-nrepl-eval is not on PATH; cannot check that a REPL is ready" >&2
        return 1
    fi
    prune_registry reserve "$root"

    set -- $(project_command "$root")
    aot_jar=
    launch_kind="plain-lein"
    if [ "$*" = "lein repl" ] && [ -x "$REPL_FASTLEIN" ]; then
        set -- "$REPL_FASTLEIN" repl :headless
        launch_kind="fastlein"
    elif [ "$*" = "lein repl" ]; then
        aot_jar="$(aot_jar_path "$root")"
        if [ -f "$aot_jar" ]; then
            touch "$aot_jar"
            set -- lein update-in :resource-paths conj "\"$aot_jar\"" -- \
                update-in :java-source-paths empty -- repl
            launch_kind="lein-aot-jar"
        fi
    fi
    log_path="$(log_path_for "$root")"
    mkdir -p "$(dirname "$log_path")"

    echo "starting REPL for $(basename "$root"), 4-40s" >&2
    launch_cmd="$(printf '%s\n' "$@")"
    cider_cmd="$(PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/repl_startup.py" cider "$root" "$@")" || cider_cmd=
    launched=false
    if [ -n "$cider_cmd" ]; then
        if with_lines "$cider_cmd" launch_repl; then
            launched=true
            launch_cmd="$cider_cmd"
        else
            # killrepl --force stops this shell and removes the lock: no retry.
            sleep 1
            if ! kill -0 "$$" 2>/dev/null || [ "$(cat "$lock_path/pid" 2>/dev/null)" != "$$" ]; then
                return 1
            fi
            cp "$log_path" "$log_path.cider" 2>/dev/null || true
            echo "runrepl: startup with cider-nrepl failed (log: $log_path.cider); retrying once without it" >&2
            rm -f "$root/.nrepl-port"
        fi
    fi
    if [ "$launched" = false ]; then
        if ! launch_repl "$@"; then
            report_startup_failure
            return 1
        fi
        if [ -n "$cider_cmd" ]; then
            echo "runrepl: started without cider-nrepl" >&2
        fi
    fi
    pid="$LAUNCH_PID"
    port="$LAUNCH_PORT"

    with_lines "$launch_cmd" register_repl "$root" "$pid" "$port" "$log_path"
    log_repl_start "$root" "$launch_ms" true "$launch_kind" "$log_path" ""
    if [ -n "$aot_jar" ] && [ ! -f "$aot_jar" ]; then
        echo "precompiling libraries in the background; later starts will be faster" >&2
        nohup nice "$SCRIPT_DIR/aot-cache.sh" build "$root" > "$REPL_CACHE_DIR/aot-build.log" 2>&1 < /dev/null &
    fi
    printf '%s\n' "$port"
}

# Runs "$@" followed by one argument per line of $1.
with_lines() {
    lines="$1"
    shift
    while IFS= read -r argument; do
        set -- "$@" "$argument"
    done <<EOF
$lines
EOF
    "$@"
}

# Starts "$@" in $root and waits until its nREPL evaluates. Sets LAUNCH_PID and
# LAUNCH_PORT, or LAUNCH_FAILURE after stopping the process. Uses the caller's
# root, log_path, lock_path and launch_kind.
launch_repl() {
    : > "$log_path"
    launch_ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || echo 0)"
    deadline=$(($(date +%s) + REPL_START_TIMEOUT))
    (
        cd "$root"
        exec env ZED_NREPL_LOG="$log_path" python3 -c '
import os
import sys
os.setsid()
os.execvpe(
    "sh",
    [
        "sh",
        "-c",
        "tail -f /dev/null | { \"$@\" >> \"$ZED_NREPL_LOG\" 2>&1; echo \"zed-nrepl: REPL process exited with status $?\" >> \"$ZED_NREPL_LOG\"; }",
        "zed-nrepl",
        *sys.argv[1:],
    ],
    os.environ,
)
' "$@"
    ) >/dev/null 2>&1 &
    LAUNCH_PID=$!
    # killrepl --force reads this to stop a startup that has no registry entry.
    printf '%s\n' "$LAUNCH_PID" > "$lock_path/child_pid"

    wait_status=0
    LAUNCH_PORT="$(wait_for_port "$root" "$log_path" "$LAUNCH_PID" "$deadline")" || wait_status=$?
    # A listening socket is not proof of readiness, and a slow JVM is not a
    # broken one: keep probing while it lives, up to the start timeout.
    while [ "$wait_status" -eq 0 ]; do
        remaining=$((deadline - $(date +%s)))
        if [ "$remaining" -le 0 ]; then
            wait_status=4
            break
        fi
        if [ "$remaining" -gt "$REPL_EVAL_TIMEOUT" ]; then
            remaining="$REPL_EVAL_TIMEOUT"
        fi
        if repl_accepts_evaluation "$LAUNCH_PORT" "$remaining"; then
            return 0
        fi
        startup_state "$LAUNCH_PID" "$log_path" || wait_status=$?
        sleep 1
    done

    case "$wait_status" in
        2) LAUNCH_FAILURE=subprocess_failed ;;
        3) LAUNCH_FAILURE=exited_early ;;
        4) LAUNCH_FAILURE=eval_failed ;;
        *) LAUNCH_FAILURE=timeout ;;
    esac
    stop_repl_process "$LAUNCH_PID" "$root" "startup failed ($LAUNCH_FAILURE)"
    log_repl_start "$root" "$launch_ms" false "$launch_kind" "$log_path" "$LAUNCH_FAILURE"
    return 1
}

report_startup_failure() {
    case "$LAUNCH_FAILURE" in
        subprocess_failed) echo "runrepl: project failed while starting nREPL in $root" >&2 ;;
        exited_early) echo "runrepl: REPL process exited before nREPL was ready in $root" >&2 ;;
        eval_failed) echo "runrepl: nREPL on port $LAUNCH_PORT did not accept an evaluation within ${REPL_START_TIMEOUT}s in $root" >&2 ;;
        *) echo "runrepl: timed out waiting for nREPL in $root after ${REPL_START_TIMEOUT}s" >&2 ;;
    esac
    print_startup_failure "$log_path"
}

log_repl_start() {
    python3 - "${CLJ_SPEED_LOG:-$HOME/.cache/clj-speed/starts.jsonl}" "$@" <<'PY' 2>/dev/null || true
import datetime
import json
import os
import sys
import time

out_path, root, launch_ms_s, ok_s, launch_kind, log_path, fail_reason = sys.argv[1:]
now_ms = int(time.time() * 1000)
try:
    launch_ms = int(launch_ms_s)
except ValueError:
    launch_ms = 0
duration_ms = max(0, now_ms - launch_ms) if launch_ms > 0 else 0
ok = ok_s == "true"

lines = []
try:
    with open(log_path, errors="replace") as handle:
        for idx, line in enumerate(handle):
            if idx >= 200:
                break
            lines.append(line.strip())
except OSError:
    pass

fast_path = False
mode = launch_kind
reason = fail_reason
detail = ""

if launch_kind == "fastlein":
    fallback = next((l for l in lines if l.startswith("fastlein:") and "plain lein" in l), "")
    clj_img = next((l for l in lines if l.startswith("clj-image:")), "")
    no_img = next((l for l in lines if l.startswith("leinlaunch:") and ("no image" in l or "without an image" in l)), "")
    leinlaunch = next((l for l in lines if l.startswith("leinlaunch:")), "")
    if fallback:
        fast_path = False
        mode = "plain-lein-fallback"
        reason = reason or fallback
        detail = fallback
    elif clj_img:
        fast_path = True
        mode = "fastlein-image"
        detail = clj_img
    elif no_img:
        fast_path = False
        mode = "fastlein-no-image"
        reason = reason or no_img
        detail = no_img
    else:
        fast_path = ok
        mode = "fastlein"
        detail = leinlaunch
elif launch_kind == "lein-aot-jar":
    fast_path = False
    reason = reason or "fastlein_not_installed"
else:
    fast_path = False
    reason = reason or "plain_lein"

record = {
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "tool": "repl",
    "worktree": root,
    "duration_ms": duration_ms,
    "ok": ok,
    "fast_path": fast_path,
    "mode": mode,
    "reason": reason,
    "detail": detail[:240],
}
os.makedirs(os.path.dirname(out_path), exist_ok=True)
with open(out_path, "a") as handle:
    handle.write(json.dumps(record, separators=(",", ":")) + "\n")
PY
}
