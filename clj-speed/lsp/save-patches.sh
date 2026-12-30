#!/bin/bash
# save-patches.sh   Writes what is changed in the two submodules back to patches/. Run it after editing them, then commit patches/.
# git status here doesn't show such edits (ignore = dirty in .gitmodules), because the applied patch would always be listed.
set -euo pipefail
cd "$(dirname "$0")"; H=$(pwd)
for m in clojure-lsp clj-kondo; do
  [ -n "$(git -C "$m" status --porcelain)" ] || { echo "$m has no changes, run build.sh first; its patch is left alone" >&2; exit 1; }
  # --full-index: otherwise the length of the hashes depends on the clone, and the patch changes without a reason.
  # A separate index, so that new files get into the diff without staging anything in the submodule.
  I=$(mktemp -d); GIT_INDEX_FILE=$I/index git -C "$m" read-tree HEAD
  GIT_INDEX_FILE=$I/index git -C "$m" add -A
  GIT_INDEX_FILE=$I/index git -C "$m" diff --cached --binary --full-index HEAD > "$I/patch"
  mv "$I/patch" "$H/patches/$m.patch"; rm -rf "$I"; echo "saved patches/$m.patch"
done
