#!/bin/bash
# build.sh OUTDIR   Builds everything into OUTDIR: fastlein (the command to run), leinlaunch, and img/ (clj-image and its sources,
# which it compiles itself with the JDK of the project when it builds an image). macOS arm64 (bash 3.2, BSD tools) and Linux.
# Needs rustc. Running it needs JDK 27.
set -e
unset CDPATH            # with it, cd can go elsewhere and prints the folder
H=$(cd "$(dirname "$0")" && pwd); [ -n "$1" ] || { echo "usage: build.sh OUTDIR" >&2; exit 2; }
mkdir -p "$1"; O=$(cd "$1" && pwd)
# One native program. It is left alone while its source and the compiler are the same: a new file is a new program to the
# security software of a managed Mac, whose check can take seconds.
sum=$( { rustc -vV; cat "$H/launcher/leinlaunch.rs"; } | cksum)
if [ -x "$O/leinlaunch" ] && [ "$(cat "$O/leinlaunch.src" 2>/dev/null)" = "$sum" ]; then echo "leinlaunch: source unchanged, not rebuilt"
else rustc --edition 2021 -O -o "$O/leinlaunch.new" "$H/launcher/leinlaunch.rs"; mv -f "$O/leinlaunch.new" "$O/leinlaunch"; echo "$sum" > "$O/leinlaunch.src"; fi
# The scripts too: only a file whose content changed is replaced.
put() { if ! cmp -s "$1" "$2"; then cp "$1" "$2.new"; [ -z "$3" ] || chmod +x "$2.new"; mv -f "$2.new" "$2"; fi; }
mkdir -p "$O/img"
(cd "$H/img" && find bin java patched clj build.sh -type f) | while IFS= read -r f; do mkdir -p "$O/img/$(dirname "$f")"; x=; [ ! -x "$H/img/$f" ] || x=1; put "$H/img/$f" "$O/img/$f" $x; done
(cd "$O/img" && find . -type f) | while IFS= read -r f; do [ -f "$H/img/$f" ] || rm -f "$O/img/$f"; done
for f in fastlein control; do put "$H/fullstart/$f" "$O/$f" x; done
echo "built $O; run: $O/fastlein repl :headless"
