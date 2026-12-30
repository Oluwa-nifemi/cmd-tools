#!/bin/bash
# Builds and runs all correctness tests (Linux harness, 4 cores and 16 GB or more; exact_cases.sh alone starts some 1800 JVMs).
# usage: verify.sh [--image] [LOGFILE]     exit status 0 = everything passed; --image: only the suites of the image tool
# Works on a copy of this checkout in a folder of its own below /tmp, with a TMPDIR of its own for each suite of the image tool, and every REPL takes a free port:
# two runs at the same time do not meet. Suites that do not disturb each other run side by side, those of the image tool with low priority.
# Needs rustc, python3, git, lein 2.12, JDK 27 and a filled ~/.m2; TOOLS = directory with jdk27, lein and lein.jar. The upgrade suite needs
# the history of the repository, so a clone, not an unpacked package.
set -uo pipefail
only=29; [ "${1:-}" != --image ] || { only=18; shift; }
[ -z "${1:-}" ] || { : > "$1" || exit 2; exec > >(tee "$1") 2>&1; }
cd "$(dirname "$0")" || exit 2
[ -f "${TOOLS:-/workspace/tools}/env.sh" ] && . "${TOOLS:-/workspace/tools}/env.sh"
V=$(mktemp -d /tmp/verify.XXXXXX) || exit 2; trap 'pkill -9 -f "$V/" ; sleep 1; rm -rf "$V"' EXIT; trap 'exit 130' INT TERM HUP
mkdir "$V/log" "$V/src"; tar cf - --exclude=./launcher/pkg --exclude=./launcher/r --exclude=./launcher/t . | tar xf - -C "$V/src"
echo "commit $(git rev-parse HEAD 2>/dev/null || echo unknown), changed files: $(git status --porcelain 2>/dev/null | wc -l), $(cat VERSION)"
echo "$(uname -sm), $(nproc) cores, $(java -version 2>&1 | sed -n 2p); $(date -u '+%F %T') UTC; in $V"
cd "$V/src" || exit 2
rustc --edition 2021 -O -o launcher/leinlaunch launcher/leinlaunch.rs || exit 1
./build.sh launcher/pkg || exit 1
C=$V/src/launcher/pkg/img/bin/clj-image; L=$V/src/launcher/pkg/leinlaunch; I=$V/src/img/test
suite() { # suite NUMBER NAME COMMAND...      (01 to 19 keep the TMPDIR of the caller: they compare with lein, whose JVM uses /tmp on Linux whatever TMPDIR says)
  local k=$1 n=$2 o="$V/log/$1" rc f r s=$SECONDS; shift 2; mkdir "$V/tmp$k"
  { echo; echo "== $n"; } > "$o"
  if [ "$k" -lt 20 ]; then "$@"; else TMPDIR="$V/tmp$k" "$@"; fi >> "$o" 2>&1; rc=$?
  f=$(grep -cE '^((FAIL|STALE|not ok)[ :]|FAIL=[1-9])' "$o"); if [ $rc != 0 ] || [ "$f" != 0 ]; then r=FAILED; else r=passed; fi
  echo "$n: $r, $(grep -cE '^(ok|PASS) |: (start0|first)=' "$o") ok, $f failed, exit $rc, $((SECONDS-s)) s" | tee "$o.sum"
  pkill -9 -f "$V/tmp$k/"; rm -rf "$V/tmp$k"
}
[ $only = 18 ] || ( suite 01 "launcher" sh launcher/test.sh
  suite 02 "features of the real project.clj" sh launcher/test_features.sh
  suite 03 "new worktree" sh launcher/test_reloc.sh
  suite 04 "editor start" python3 launcher/test_editor.py
  suite 05 "Homebrew, new worktree" python3 launcher/test_mac.py
  suite 06 "javac output recorded after the start" python3 launcher/test_javac_later.py launcher/leinlaunch
  suite 07 "image start" bash fullstart/verify.sh
  suite 08 "installed package" python3 test_install.py
  suite 09 "images built ahead" python3 test_ahead.py
  suite 10 "failed starts" python3 test_failed.py
  suite 11 "upgrade" python3 test_upgrade.py ) & jobs=$!
( renice -n 19 $BASHPID > /dev/null
  suite 20 "stale code gate" bash "$I/stale_cases.sh" "$C"
  suite 21 "classes looked up by name" bash "$I/class_by_name.sh" "$C"
  suite 22 "Java sources edited" env LC_CTYPE=C.UTF-8 bash "$I/java_source.sh" "$C" "$L"
  suite 23 "state that macros of libraries keep" bash "$I/library_state.sh" "$C"
  n=24; for t in load_threads constants types_at_once load_failures load_semantics; do suite $n "$t" bash "$I/$t.sh" "$C"; n=$((n+1)); done
  suite 30 "overlapping builds" bash "$I/two_builds.sh" "$C"
  suite 31 "exact or prefix" bash "$I/prefix_cases.sh" "$C"
  # all but lazy_class, a known limit that compiled Clojure files have too (img/test/prefix-cases/README.md)
  suite 32 "exact or prefix, more cases" bash "$I/prefix-cases/prefix_cases.sh" "$C" $(grep -o '; then new [a-z_0-9]*' "$I/prefix-cases/prefix_cases.sh" | sed 's/.* //' | grep -v '^lazy_class$')
  suite 33 "rebuilt image is exact" bash "$I/exact_rebuild.sh" "$C"
  suite 34 "killed builds" bash "$I/kill_build.sh" "$C" 20
  suite 35 "image tool" bash "$I/run.sh" -r 4 ) & jobs="$jobs $!"
for k in 0 1 2; do ( renice -n 19 $BASHPID > /dev/null; suite 4$k "invented projects, image against source (exact_cases.sh), part $((k+1)) of 3" env PART=$k/3 bash "$I/exact_cases.sh" "$C" ) & jobs="$jobs $!"; done
wait $jobs      # without names it would wait for tee as well, for ever
for f in "$V"/log/??; do cat "$f"; done
echo; echo "SUMMARY"; cat "$V"/log/*.sum; n=$(ls "$V"/log/*.sum | wc -l)
if [ "$n" = $only ] && ! grep -v ': passed, ' "$V"/log/*.sum > /dev/null; then echo "ALL $n SUITES PASSED"; exit 0; fi
echo "NOT PASSED ($n of $only suites ran)"; exit 1
