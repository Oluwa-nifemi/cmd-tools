#!/bin/bash
# uninstall.sh DEST-DIR [--caches [PROJECT...]]
# Removes what install.sh put into DEST-DIR. With --caches also the caches only this build uses:
# the machine-wide ones, and .lsp/.cache/db.store and .lsp/.cache/clj-kondo of each PROJECT (or worktree).
# The caches of the released clojure-lsp have other names and are left alone.
set -e
D=$1; [ -n "$D" ] || { echo "usage: $0 DEST-DIR [--caches [PROJECT...]]"; exit 2; }; shift
if [ -f "$D/clojure-lsp" ] && ! grep -q 'clojure-lsp launcher: JVM with a JDK AOT cache' "$D/clojure-lsp"; then echo "$D/clojure-lsp is not ours, nothing removed"; exit 1; fi
rm -f "$D/clojure-lsp" "$D/clojure-lsp-standalone.jar" "$D/clojure-lsp.aot" "$D/clojure-lsp.jdk" "$D/depscan" "$D/depscan.src" "$D/depscan-build.log"; rmdir "$D" 2>/dev/null || true
echo "removed the program from $D"
if [ "$1" = --caches ]; then shift
  C=${XDG_CACHE_HOME:-$HOME/.cache}/clojure-lsp
  for d in "$C/jar-analysis" "$C/worktrees" "$C/db.store"; do [ ! -e "$d" ] || { rm -rf "$d"; echo "removed $d"; }; done
  for p in "$@"; do for d in "$p/.lsp/.cache/db.store" "$p/.lsp/.cache/clj-kondo"; do [ ! -e "$d" ] || { rm -rf "$d"; echo "removed $d"; }; done; done
fi
echo "Restart the editor; it finds the clojure-lsp that is next on PATH: $(command -v clojure-lsp || echo none)"
