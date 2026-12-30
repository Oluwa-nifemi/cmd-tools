#!/bin/bash
# One command for the baseline and the new launcher: builds this checkout, generates the 1000-namespace project, and
# times every kind of start from process start to the first nREPL eval of (+ 1 2).
#   bench/full.sh WORKDIR [RUNS]      WORKDIR must not exist; RUNS (3) starts of every kind; about 50 minutes, 8 GB of disk and of memory
# Needs java and javac 27, lein 2.12, rustc, git, python3 on PATH. Jars are fetched into ~/.m2 by lein (slow the first time).
# Written for Linux and macOS (bash 3.2), run on Linux only. Images are built only where it says so, never beside a timed start.
set -euo pipefail
H=$(cd "$(dirname "$0")/.." && pwd); W=$1; N=${2:-3}; mkdir "$W"; W=$(cd "$W" && pwd)
[ -f /workspace/tools/env.sh ] && . /workspace/tools/env.sh
# a locale that exists: python gives the starts it makes another LC_CTYPE otherwise, and that is part of the plan's key
L=en_US.UTF-8; locale -a | grep -qi '^en_US.utf-*8$' || L=C.UTF-8
export LEIN_HOME=$W/lein-home LC_CTYPE=${LC_CTYPE:-$L} LEIN_SILENT=1 FASTLEIN_NO_PREPARE=1 LEINLAUNCH_NO_BUILD=1; mkdir -p "$LEIN_HOME"
use() { export FASTLEIN_CACHE=$W/$1; C=$FASTLEIN_CACHE; }; use cache
F=$W/bin/fastlein; P=$W/main
one() { python3 "$H/bench/bench.py" -n 1 -d "$PWD" -- "$@" | grep -v '^n='; grep -h '^clj-image' /tmp/bench-last.log || true; }
B() { python3 "$H/bench/bench.py" -n "$N" -d "$PWD" -- "$@"; grep -h '^clj-image' /tmp/bench-last.log || true; }
say() { echo; echo "== $*"; }
each() { tee "$W/t"; sed -n 's/^run 1: *\([0-9.]*\) s.*/\1/p' "$W/t" | sort -n | awk '{a[NR]=$1} END {printf "n=%d median %.3f s  min %.3f  max %.3f\n", NR, NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2, a[1], a[NR]}'; }
build() {  # an image of the files as they are, in the foreground
  local s=$SECONDS p; p=$(LEINLAUNCH_CACHE=$C/plans "$W/bin/leinlaunch" plan repl :headless)
  "$W/bin/img/bin/clj-image" build "$p" "$C/images" > "$W/build.log" 2>&1 || { tail -5 "$W/build.log"; exit 1; }
  echo "image built in $((SECONDS-s)) s ($(sed -n 's/^clj-image: seconds: //p' "$W/build.log")); $(grep -c '^compile ' "$W/build.log") units compiled, $(grep -c '^cached ' "$W/build.log" || true) taken from the image before"; }
echo "machine: $(uname -sm), $(getconf _NPROCESSORS_ONLN) cores; $(java -version 2>&1 | grep -i 'runtime' | head -1); commit $(git -C "$H" rev-parse --short HEAD 2>/dev/null || echo none); $(uptime | sed 's/.*load/load/')"
mkdir -p "$P/resources"; GROOT=$P GLIBS=$H/fixtures/libs-sel.txt python3 "$H/fixtures/gen2.py"; cp "$H/fixtures/project-830.clj" "$P/project.clj"
cd "$P"; printf '.nrepl-port\ntarget/\n' > .gitignore; git init -q; git add -A; git -c user.name=b -c user.email=b@b commit -qm project
OLDDEP='org.clojure/data.zip "1.1.1"'; NEWDEP='org.clojure/data.zip "1.1.0"'; grep -q "$OLDDEP" project.clj
cp project.clj ../p1; sed "s#$OLDDEP#$NEWDEP#" ../p1 > project.clj; lein classpath > /dev/null; cp ../p1 project.clj   # fetch both versions, untimed
echo "classpath entries: $(lein classpath | tail -1 | tr ':' '\n' | wc -l | tr -d ' '), app namespaces: $(find src -name '*.clj' | wc -l | tr -d ' ')"
"$H/build.sh" "$W/bin"
say "BASELINE: lein repl :headless"; B lein repl :headless
say "fastlein, very first start of the project: runs lein, no plan, no image (an empty cache each time)"
i=0; while [ $i -lt "$N" ]; do i=$((i+1)); use "first$i"; one "$F" repl :headless; done | each
use cache; one "$F" repl :headless > /dev/null; build
say "fastlein, restart: exact image"; B "$F" repl :headless
say "fastlein, first start ever in a new worktree"; i=0
while [ $i -lt "$N" ]; do i=$((i+1)); git worktree add -q -b "wt$i" "$W/wt$i"; cd "$W/wt$i"; one "$F" repl :headless; cd "$P"; done | each
cd "$W/wt1"
python3 - > "$W/targets" <<'E'
import glob,re
s={}
for p in glob.glob('src/acme/*/*.clj'):
    t=open(p).read(); s[re.search(r'\(ns (\S+)',t).group(1)]=(p,t)
rd={}
for n,(p,t) in s.items():
    for d in re.findall(r'\[(acme\S+) :as',t): rd.setdefault(d,set()).add(n)
def tr(n):
    seen=set(); q=[n]
    while q:
        for m in rd.get(q.pop(),()):
            if m not in seen: seen.add(m); q.append(m)
    return len(seen)
c=sorted((tr(n),n) for n in s)
leaf=c[0]; macro=[x for x in c if 'defmacro with-ctx' in s[x[1]][1]][-1]; plain=[x for x in c if 'defmacro' not in s[x[1]][1]][-1]
for x in (leaf,macro,plain): print(s[x[1]][0],x[0])
E
line() { sed -n "${1}p" "$W/targets"; }
f=$(line 1 | cut -d' ' -f1); say "fastlein right after an edit to a leaf namespace: $(line 1) dependents"; echo '(def edited-leaf 1)' >> "$f"; B "$F" repl :headless; git checkout -q "$f"
f=$(line 3 | cut -d' ' -f1); say "fastlein right after adding a def to a widely used namespace without macros: $(line 3) dependents"; echo '(def edited-fn 1)' >> "$f"; B "$F" repl :headless; git checkout -q "$f"
f=$(line 2 | cut -d' ' -f1); say "fastlein right after an edit to a widely used MACRO: $(line 2) dependents"
python3 - "$f" <<'E'
import sys,re
p=sys.argv[1]; t=open(p).read(); n=re.sub(r'\{:ns (\d+) :at',r'{:edited true :ns \1 :at',t,count=1); assert n!=t; open(p,'w').write(n)
E
B "$F" repl :headless; build
say "fastlein after the macro edit, once its image is built"; B "$F" repl :headless; git checkout -q "$f"
say "fastlein with the edits undone"; B "$F" repl :headless
say "fastlein right after a change to the dependency list ($OLDDEP -> $NEWDEP): runs lein, no image fits"
sed "s#$OLDDEP#$NEWDEP#" ../p1 > project.clj; cp -R "$W/cache/plans" "$W/plans0"
i=0; while [ $i -lt "$N" ]; do i=$((i+1)); rm -rf "$W/cache/plans"; cp -R "$W/plans0" "$W/cache/plans"; one "$F" repl :headless; done | each
build; say "fastlein after the dependency change, once its image is built"; B "$F" repl :headless
echo; echo "disk: $(du -sh "$W/cache/images" | cut -f1) for $(find "$W/cache/images" -path '*/gen-*/meta' | wc -l | tr -d ' ') images and their unit stores"; echo FINISHED
