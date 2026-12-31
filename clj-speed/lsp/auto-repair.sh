#!/bin/sh
# Background auto-repair for clojure-lsp-fast when the JDK upgrades or the AOT cache is missing/stale.
# Safe to trigger concurrently from multiple editor windows: guarded by an atomic lock dir.
set -eu

DEST="${1:-$HOME/.local/clojure-lsp-fast}"
REASON="${2:-unknown}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)"
STATE_DIR="${CLJ_SPEED_STATE_DIR:-${HOME}/.cache/clj-speed}"
LOCK_DIR="${STATE_DIR}/lsp-repair.lock"
LOG_FILE="${STATE_DIR}/lsp-repair.log"
STARTS_LOG="${CLJ_SPEED_LOG:-${STATE_DIR}/starts.jsonl}"

resolve_java_home() {
    java_bin="$1"
    [ -x "$java_bin" ] || return 1
    jh="$("$java_bin" -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java\.home = //p' | head -n 1)"
    if [ -n "$jh" ] && [ -x "$jh/bin/java" ]; then
        printf '%s\n' "$jh"
        return 0
    fi
    return 1
}

java_major_version() {
    java_bin="$1"
    ver="$("$java_bin" -version 2>&1 | sed -n 's/.*version "\([^"]*\)".*/\1/p' | head -n 1)"
    case "$ver" in
        1.*) printf '%s\n' "$ver" | cut -d. -f2 ;;
        *)   printf '%s\n' "$ver" | sed 's/[^0-9].*//' ;;
    esac
}

find_jdk() {
    fallback=""
    check_java_bin() {
        cand_bin="$1"
        [ -x "$cand_bin" ] || return 1
        cand_home="$(resolve_java_home "$cand_bin")" || return 1
        major="$(java_major_version "$cand_home/bin/java")"
        case "$major" in
            ''|*[!0-9]*) major=0 ;;
        esac
        if [ "$major" -ge 25 ]; then
            printf '%s\n' "$cand_home"
            return 0
        fi
        if [ -z "$fallback" ]; then
            fallback="$cand_home"
        fi
        return 1
    }

    if [ -n "${JAVA_HOME:-}" ] && check_java_bin "$JAVA_HOME/bin/java"; then
        return 0
    fi
    if command -v brew >/dev/null 2>&1; then
        bp="$(brew --prefix openjdk 2>/dev/null || true)"
        if [ -n "$bp" ]; then
            for cand in \
                "$bp/libexec/openjdk.jdk/Contents/Home/bin/java" \
                "$bp/libexec/bin/java" \
                "$bp/bin/java"; do
                if check_java_bin "$cand"; then
                    return 0
                fi
            done
        fi
    fi
    for cand in \
        /opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home/bin/java \
        /usr/local/opt/openjdk/libexec/openjdk.jdk/Contents/Home/bin/java \
        /home/linuxbrew/.linuxbrew/opt/openjdk/libexec/bin/java \
        /home/linuxbrew/.linuxbrew/opt/openjdk/bin/java; do
        if check_java_bin "$cand"; then
            return 0
        fi
    done
    if [ -x /usr/libexec/java_home ]; then
        for flag in "-v 25+" ""; do
            if [ -n "$flag" ]; then
                jh="$(/usr/libexec/java_home -v 25+ 2>/dev/null || true)"
            else
                jh="$(/usr/libexec/java_home 2>/dev/null || true)"
            fi
            if [ -n "$jh" ] && check_java_bin "$jh/bin/java"; then
                return 0
            fi
        done
    fi
    if java_on_path="$(command -v java 2>/dev/null || true)" && [ -n "$java_on_path" ]; then
        if check_java_bin "$java_on_path"; then
            return 0
        fi
    fi
    for cand in \
        "$HOME/.sdkman/candidates/java/current/bin/java" \
        /usr/lib/jvm/java-27*/bin/java \
        /usr/lib/jvm/java-26*/bin/java \
        /usr/lib/jvm/java-25*/bin/java \
        /usr/lib/jvm/temurin-27*/bin/java \
        /usr/lib/jvm/temurin-26*/bin/java \
        /usr/lib/jvm/temurin-25*/bin/java \
        /usr/lib/jvm/openjdk-27*/bin/java \
        /usr/lib/jvm/openjdk-26*/bin/java \
        /usr/lib/jvm/openjdk-25*/bin/java \
        /usr/lib/jvm/default-java/bin/java; do
        if check_java_bin "$cand"; then
            return 0
        fi
    done

    if [ -n "$fallback" ]; then
        printf '%s\n' "$fallback"
        return 0
    fi
    return 1
}

if [ "${1:-}" = "--print-jdk" ]; then
    find_jdk
    exit $?
fi

mkdir -p "$STATE_DIR"

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    old_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
        exit 0
    fi
    # Clear abandoned lock (dead PID or older than 20 minutes)
    if [ -z "$old_pid" ] && [ -z "$(find "$LOCK_DIR" -maxdepth 0 -mmin +20 2>/dev/null)" ]; then
        exit 0
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi

trap 'rm -rf "$LOCK_DIR"' EXIT HUP INT TERM
printf '%s\n' "$$" > "$LOCK_DIR/pid"

start_s="$(date +%s)"
ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ok=false
detail=""

if new_jh="$(find_jdk)"; then
    if bash "$SCRIPT_DIR/install.sh" "$DEST" "$new_jh" >> "$LOG_FILE" 2>&1; then
        ok=true
        detail="rebuilt AOT with $new_jh"
    else
        detail="install.sh failed; see $LOG_FILE"
    fi
else
    detail="no JDK found"
fi

end_s="$(date +%s)"
duration_ms=$(( (end_s - start_s) * 1000 ))

python3 - "$STARTS_LOG" "$ts" "$ok" "$REASON" "$detail" "$duration_ms" <<'PY' 2>/dev/null || true
import json, os, sys
path, ts, ok_s, reason, detail, dur_s = sys.argv[1:]
os.makedirs(os.path.dirname(path), exist_ok=True)
rec = {
    "ts": ts,
    "tool": "lsp-repair",
    "worktree": "",
    "duration_ms": int(dur_s),
    "ok": ok_s == "true",
    "fast_path": ok_s == "true",
    "mode": "auto-repair",
    "reason": reason,
    "detail": detail,
}
with open(path, "a") as f:
    f.write(json.dumps(rec, separators=(",", ":")) + "\n")
PY
