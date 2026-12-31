#!/bin/bash
# Cleanly uninstalls fastlein and clojure-lsp-fast on macOS and Linux.
# Idempotent: safe to run if one or both tools are already removed.
set -eu
unset CDPATH

ROOT=$(cd "$(dirname "$0")" && pwd -P)
REPL_PREFIX="${HOME}/.local/share/fastlein"
LSP_DIR="${HOME}/.local/clojure-lsp-fast"
STATE_DIR="${CLJ_SPEED_STATE_DIR:-${HOME}/.cache/clj-speed}"
SKIP_REPL=0
SKIP_LSP=0
KEEP_CACHE=0

usage() {
  cat <<'EOF'
Usage: teardown.sh [OPTIONS]

Uninstall fastlein and clojure-lsp-fast cleanly.

Options:
  --repl-prefix DIR  fastlein install directory (default: ~/.local/share/fastlein)
  --lsp-dir DIR      clojure-lsp-fast install directory (default: ~/.local/clojure-lsp-fast)
  --skip-repl        Leave fastlein installed
  --skip-lsp         Leave clojure-lsp-fast installed
  --keep-cache       Keep fastlein images, clojure-lsp caches, and clj-speed logs
  -h, --help         Show this help message
EOF
}

die() {
  echo "teardown.sh: $*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repl-prefix) [ $# -gt 1 ] || die "--repl-prefix requires a directory"; REPL_PREFIX="$2"; shift 2 ;;
    --repl-prefix=*) REPL_PREFIX="${1#*=}"; shift ;;
    --lsp-dir) [ $# -gt 1 ] || die "--lsp-dir requires a directory"; LSP_DIR="$2"; shift 2 ;;
    --lsp-dir=*) LSP_DIR="${1#*=}"; shift ;;
    --skip-repl) SKIP_REPL=1; shift ;;
    --skip-lsp) SKIP_LSP=1; shift ;;
    --keep-cache) KEEP_CACHE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (run with --help)" ;;
  esac
done

if [ "$SKIP_REPL" -eq 0 ]; then
  echo "==> Uninstalling fastlein from ${REPL_PREFIX}"
  if [ -x "${REPL_PREFIX%/}/fastlein" ]; then
    if [ "$KEEP_CACHE" -eq 1 ]; then
      "${REPL_PREFIX%/}/fastlein" :uninstall --keep-cache
    else
      "${REPL_PREFIX%/}/fastlein" :uninstall
    fi
  else
    echo "fastlein not found in ${REPL_PREFIX}; skipping."
  fi
fi

if [ "$SKIP_LSP" -eq 0 ]; then
  echo "==> Uninstalling clojure-lsp-fast from ${LSP_DIR}"
  if [ -d "$LSP_DIR" ]; then
    if [ "$KEEP_CACHE" -eq 1 ]; then
      bash "$ROOT/lsp/uninstall.sh" "$LSP_DIR"
    else
      bash "$ROOT/lsp/uninstall.sh" "$LSP_DIR" --caches
    fi
  else
    echo "clojure-lsp-fast not found in ${LSP_DIR}; skipping."
  fi
fi

if [ "$KEEP_CACHE" -eq 0 ] && [ "$SKIP_REPL" -eq 0 ] && [ "$SKIP_LSP" -eq 0 ]; then
  if [ -d "$STATE_DIR" ]; then
    rm -rf "$STATE_DIR"
    echo "Removed clj-speed state/logs in ${STATE_DIR}"
  fi
elif [ "$KEEP_CACHE" -eq 1 ]; then
  echo "Kept caches and clj-speed logs (--keep-cache)."
fi

if [ "$SKIP_LSP" -eq 0 ]; then
  cat <<EOF

=== Editor Cleanup Reminder ===
Remove the custom clojure-lsp binary path (${LSP_DIR%/}/clojure-lsp) from your editor settings and restart your editor:
  - Zed:            remove "lsp.clojure-lsp.binary.path" in ~/.config/zed/settings.json
  - VS Code/Calva:  remove "calva.clojureLspPath" in settings.json
  - Emacs:          remove the eglot / lsp-mode clojure-lsp override
  - Neovim:         remove the custom cmd from vim.lsp.config('clojure_lsp', ...)
EOF
fi
