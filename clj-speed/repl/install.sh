#!/bin/bash
# Installs fastlein: a command that takes lein's arguments and starts "repl :headless" fast. lein itself is not touched.
#   ./install.sh [--prefix DIR] [--link DIR]
# --prefix: where the programs go (default ~/.local/share/fastlein). --link: a folder on your PATH that gets the command (optional).
# Undo: fastlein :uninstall. macOS (bash 3.2) and Linux. Needs rustc and JDK 27. Safe to repeat: unchanged programs stay as they are.
set -eu
unset CDPATH            # with it, cd can go elsewhere and prints the folder
H=$(cd "$(dirname "$0")" && pwd); P=$HOME/.local/share/fastlein; L=
die() { echo "install.sh: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case $1 in
    --prefix) [ $# -gt 1 ] || die "--prefix needs a folder"; P=$2; shift 2 ;;
    --link) [ $# -gt 1 ] || die "--link needs a folder"; L=$2; shift 2 ;;
    *) die "unknown argument $1 (see the head of $0)" ;;
  esac
done
command -v rustc >/dev/null || die "rustc is needed (brew install rust)"
if [ -n "$L" ]; then
  L=$(cd "$L" 2>/dev/null && pwd) || die "no such folder for --link"
  if [ -e "$L/fastlein" ] || [ -L "$L/fastlein" ]; then [ -L "$L/fastlein" ] && case $(readlink "$L/fastlein") in */fastlein) true ;; *) false ;; esac || die "$L/fastlein exists and is not ours"; fi
fi
if [ -d "$P" ] && [ -n "$(ls -A "$P")" ] && [ ! -f "$P/version" ]; then die "$P is not empty and not an installation of fastlein"; fi
mkdir -p "$P"; P=$(cd "$P" && pwd)
T=$P/.new; rm -rf "$T"; mkdir "$T"; trap 'rm -rf "$T"' EXIT
# Built in place: build.sh replaces only files whose content changed, each by a rename, so that programs that run are not disturbed
# and the security check of a managed Mac sees no new programs without a reason. If compiling fails, nothing was changed.
bash "$H/build.sh" "$P" > "$T/log" 2>&1 || { cat "$T/log" >&2; die "the build failed; the installed programs are the old ones"; }
cat "$H/VERSION" > "$P/version" 2>/dev/null || echo "$(git -C "$H" describe --always 2>/dev/null || echo unknown)" > "$P/version"
if [ -n "$L" ]; then ln -sf "$P/fastlein" "$L/fastlein.tmp.$$" && mv -f "$L/fastlein.tmp.$$" "$L/fastlein"; echo "$L/fastlein" > "$P/link"; fi
echo "installed $(cat "$P/version") in $P"
C=${FASTLEIN_CACHE:-$HOME/.cache/fastlein}
if [ -d "$C/images" ]; then
  echo "in the background: old images that this version cannot use are removed, known projects are prepared again (fastlein :status, $C/images/upgrade.log)"
  set -m; nohup bash "$P/control" :upgrade </dev/null >/dev/null 2>&1 & set +m; disown 2>/dev/null || true
fi
echo "command: $([ -n "$L" ] && echo "$L/fastlein" || echo "$P/fastlein") repl :headless      (then :status, :off, :on, :prepare, :uninstall)"
