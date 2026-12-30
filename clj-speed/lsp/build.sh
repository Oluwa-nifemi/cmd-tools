#!/bin/bash
# build.sh   Gets clojure-lsp and clj-kondo, puts our changes on them and builds the server jar. install.sh installs the result.
# Both are other people's repositories, so this repo only keeps the upstream commit (submodule) and our changes (patches/*.patch).
set -euo pipefail
cd "$(dirname "$0")"; H=$(pwd)
for m in clojure-lsp clj-kondo; do
  # Only when it is missing: "submodule update" on an existing one could move it off the commit someone is working on.
  [ -e "$m/.git" ] || git submodule update --init "$m"
  # The patch stays uncommitted in the submodule, so the pin keeps pointing at a commit that exists upstream.
  # Asking "can it be taken off?" is how we see that it is on already; that makes this script safe to repeat.
  if [ -z "$(git -C "$m" status --porcelain)" ]; then git -C "$m" apply --whitespace=nowarn "$H/patches/$m.patch"; echo "$m: patch applied"
  elif git -C "$m" apply --check -R "$H/patches/$m.patch" 2>/dev/null; then echo "$m: patch is on already"
  else echo "$m: has edits that are not in patches/$m.patch, building with them (save-patches.sh keeps them)"; fi
done
# clojure-lsp's lib/deps.edn takes clj-kondo from ../../clj-kondo, so the two have to stay side by side.
cd clojure-lsp/cli && clojure -T:build prod-jar
