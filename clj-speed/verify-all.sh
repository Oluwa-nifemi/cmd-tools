#!/bin/bash
# Non-destructive verification suite for clj-speed (fastlein + clojure-lsp-fast).
# Runs install/uninstall isolation checks in a temporary directory so live installs and caches are never modified.
set -eu
unset CDPATH

ROOT=$(cd "$(dirname "$0")" && pwd -P)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/clj-speed-verify.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

step() {
  echo ""
  echo "==> $1"
}

ok() {
  PASS=$((PASS + 1))
  echo "  [PASS] $1"
}

fail() {
  FAIL=$((FAIL + 1))
  echo "  [FAIL] $1" >&2
}

LIVE_REPL="${HOME}/.local/share/fastlein"
LIVE_LSP="${HOME}/.local/clojure-lsp-fast"

snapshot_dir() {
  local d="$1"
  if [ -d "$d" ]; then
    (cd "$d" && find . -maxdepth 2 -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
      cksum "$f"
    done) | cksum
  else
    echo "absent"
  fi
}

LIVE_REPL_BEFORE="$(snapshot_dir "$LIVE_REPL")"
LIVE_LSP_BEFORE="$(snapshot_dir "$LIVE_LSP")"

step "1. Shell syntax checks"
for f in setup.sh teardown.sh verify-all.sh repl/install.sh lsp/build.sh lsp/install.sh lsp/uninstall.sh; do
  if bash -n "$ROOT/$f"; then
    ok "bash -n $f"
  else
    fail "bash -n $f"
  fi
done
if sh -n "$ROOT/lsp/auto-repair.sh"; then
  ok "sh -n lsp/auto-repair.sh"
else
  fail "sh -n lsp/auto-repair.sh"
fi

step "2. Prerequisite preflight (setup.sh --check-only)"
if bash "$ROOT/setup.sh" --check-only; then
  ok "setup.sh --check-only"
else
  fail "setup.sh --check-only"
fi

step "3. Editor configuration snippets (setup.sh --print-editor-config)"
EDITOR_OUT="$(bash "$ROOT/setup.sh" --print-editor-config --lsp-dir "$TMP/lsp" --repl-prefix "$TMP/repl" --link-dir "$TMP/bin")"
for needle in "Zed" "VS Code / Calva" "Emacs (eglot)" "Emacs (lsp-mode)" "Neovim" "$TMP/lsp/clojure-lsp" "$TMP/bin/fastlein"; do
  if printf '%s\n' "$EDITOR_OUT" | grep -qF "$needle"; then
    ok "editor config contains: $needle"
  else
    fail "editor config missing: $needle"
  fi
done

step "4. Portable JDK detection (lsp/auto-repair.sh --print-jdk)"
DETECTED_JDK="$(sh "$ROOT/lsp/auto-repair.sh" --print-jdk)"
if [ -n "$DETECTED_JDK" ] && [ -x "$DETECTED_JDK/bin/java" ]; then
  ok "auto-repair.sh --print-jdk -> $DETECTED_JDK"
else
  fail "auto-repair.sh --print-jdk failed (got: $DETECTED_JDK)"
fi

step "5. Health check and smoke tests (health-check.py --smoke)"
if python3 "$ROOT/health-check.py" --smoke; then
  ok "health-check.py --smoke"
else
  fail "health-check.py --smoke"
fi
if python3 "$ROOT/health-check.py" --json | python3 -c 'import json, sys; d = json.load(sys.stdin); assert "status" in d and "install" in d'; then
  ok "health-check.py --json produces valid JSON"
else
  fail "health-check.py --json failed"
fi

step "6. Isolated fastlein install, smoke, idempotency, and teardown"
ISO_REPL="$TMP/repl"
ISO_BIN="$TMP/bin"
ISO_FL_CACHE="$TMP/fastlein-cache"
ISO_XDG_CACHE="$TMP/xdg-cache"
ISO_STATE="$TMP/clj-speed-state"
mkdir -p "$ISO_FL_CACHE" "$ISO_XDG_CACHE" "$ISO_STATE"

if FASTLEIN_CACHE="$ISO_FL_CACHE" bash "$ROOT/setup.sh" --skip-lsp --repl-prefix "$ISO_REPL" --link-dir "$ISO_BIN"; then
  ok "setup.sh --skip-lsp (fresh isolated install)"
else
  fail "setup.sh --skip-lsp (fresh isolated install)"
fi

if [ -L "$ISO_BIN/fastlein" ] && [ -x "$ISO_REPL/fastlein" ]; then
  ok "fastlein binary and symlink created in temp dirs"
else
  fail "fastlein binary or symlink missing"
fi

if FASTLEIN_CACHE="$ISO_FL_CACHE" "$ISO_BIN/fastlein" :status >/dev/null; then
  ok "isolated fastlein :status"
else
  fail "isolated fastlein :status"
fi

if FASTLEIN_CACHE="$ISO_FL_CACHE" "$ISO_BIN/fastlein" :off >/dev/null && [ -e "$ISO_REPL/off" ] \
   && FASTLEIN_CACHE="$ISO_FL_CACHE" "$ISO_BIN/fastlein" :on >/dev/null && [ ! -e "$ISO_REPL/off" ]; then
  ok "isolated fastlein :off / :on toggle"
else
  fail "isolated fastlein :off / :on toggle"
fi

if FASTLEIN_CACHE="$ISO_FL_CACHE" bash "$ROOT/setup.sh" --skip-lsp --repl-prefix "$ISO_REPL" --link-dir "$ISO_BIN" >/dev/null; then
  ok "setup.sh --skip-lsp is idempotent"
else
  fail "setup.sh --skip-lsp idempotency failed"
fi

touch "$ISO_FL_CACHE/sentinel"
if FASTLEIN_CACHE="$ISO_FL_CACHE" CLJ_SPEED_STATE_DIR="$ISO_STATE" bash "$ROOT/teardown.sh" --skip-lsp --repl-prefix "$ISO_REPL" --keep-cache; then
  if [ ! -e "$ISO_REPL/fastlein" ] && [ ! -L "$ISO_BIN/fastlein" ] && [ -f "$ISO_FL_CACHE/sentinel" ]; then
    ok "teardown.sh --skip-lsp --keep-cache removed binaries and preserved cache"
  else
    fail "teardown.sh --skip-lsp --keep-cache left unexpected state"
  fi
else
  fail "teardown.sh --skip-lsp --keep-cache failed"
fi

step "7. Isolated clojure-lsp-fast install, smoke, and teardown"
ISO_LSP="$TMP/lsp"
JAR_PATH="$ROOT/lsp/clojure-lsp/cli/target/clojure-lsp-standalone.jar"
if [ ! -f "$JAR_PATH" ]; then
  bash "$ROOT/lsp/build.sh"
fi

if XDG_CACHE_HOME="$ISO_XDG_CACHE" CLJ_SPEED_STATE_DIR="$ISO_STATE" CLJ_SPEED_LOG="$ISO_STATE/starts.jsonl" \
   TRAIN=cold SCANNER=off bash "$ROOT/lsp/install.sh" "$ISO_LSP" "$DETECTED_JDK"; then
  ok "lsp/install.sh (isolated AOT install)"
else
  fail "lsp/install.sh (isolated AOT install)"
fi

if [ -x "$ISO_LSP/clojure-lsp" ] && [ -s "$ISO_LSP/clojure-lsp.aot" ] && [ -f "$ISO_LSP/clojure-lsp.jdk" ]; then
  ok "isolated clojure-lsp launcher, AOT cache, and JDK stamp created"
else
  fail "isolated clojure-lsp artifacts missing"
fi

if CLJ_SPEED_LOG="$ISO_STATE/starts.jsonl" CLOJURE_LSP_NO_AUTO_REPAIR=1 "$ISO_LSP/clojure-lsp" --version >/dev/null; then
  ok "isolated clojure-lsp --version"
else
  fail "isolated clojure-lsp --version"
fi

if XDG_CACHE_HOME="$ISO_XDG_CACHE" CLJ_SPEED_STATE_DIR="$ISO_STATE" bash "$ROOT/teardown.sh" --skip-repl --lsp-dir "$ISO_LSP"; then
  if [ ! -e "$ISO_LSP/clojure-lsp" ] && [ ! -e "$ISO_LSP/clojure-lsp.aot" ]; then
    ok "teardown.sh --skip-repl removed isolated clojure-lsp-fast"
  else
    fail "teardown.sh --skip-repl left files in $ISO_LSP"
  fi
else
  fail "teardown.sh --skip-repl failed"
fi

if XDG_CACHE_HOME="$ISO_XDG_CACHE" FASTLEIN_CACHE="$ISO_FL_CACHE" CLJ_SPEED_STATE_DIR="$ISO_STATE" \
   bash "$ROOT/teardown.sh" --repl-prefix "$ISO_REPL" --lsp-dir "$ISO_LSP" >/dev/null; then
  ok "teardown.sh is idempotent on already-removed dirs"
else
  fail "teardown.sh idempotency failed"
fi

step "8. Live installation safety check"
LIVE_REPL_AFTER="$(snapshot_dir "$LIVE_REPL")"
LIVE_LSP_AFTER="$(snapshot_dir "$LIVE_LSP")"
if [ "$LIVE_REPL_BEFORE" = "$LIVE_REPL_AFTER" ] && [ "$LIVE_LSP_BEFORE" = "$LIVE_LSP_AFTER" ]; then
  ok "live ~/.local/share/fastlein and ~/.local/clojure-lsp-fast untouched"
else
  fail "live install directories changed during verification!"
fi

echo ""
echo "=== Verification Summary: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
