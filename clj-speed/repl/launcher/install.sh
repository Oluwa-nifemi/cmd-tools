#!/bin/sh
# Put leinlaunch in front of lein, under the name "lein". Reversible.
#   sh install.sh install [DIR]   DIR defaults to the directory of the "lein" on PATH
#   sh install.sh uninstall [DIR]
#   sh install.sh status [DIR]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
conf="$HOME/.config/leinlaunch"
cmd=${1:-status}
dir=${2:-}
if [ -z "$dir" ]; then
  found=$(command -v lein) || { echo "no lein on PATH; give the directory" >&2; exit 1; }
  dir=$(dirname "$found")
fi
target="$dir/lein"
orig="$dir/lein.leinlaunch-orig"
ours() { [ -f "$target" ] && grep -q "leinlaunch: " "$target" 2>/dev/null && [ "$(head -c 2 "$target")" != "#!" ]; }
case $cmd in
  install)
    bin="$here/leinlaunch"
    [ -x "$bin" ] || { echo "build first: rustc --edition 2021 -O -o leinlaunch leinlaunch.rs" >&2; exit 1; }
    if ours; then :                       # upgrade in place; the original stays where it is
    elif [ -e "$target" ] || [ -L "$target" ]; then
      [ ! -e "$orig" ] && [ ! -L "$orig" ] || { echo "$orig already exists; uninstall first" >&2; exit 1; }
      mv "$target" "$orig"                # keeps a relative (Homebrew) symlink valid: same directory
    fi
    # The same file if possible (hard link), and no new file when nothing changed: security software may hold up new programs.
    if ! cmp -s "$bin" "$target"; then
      { ln "$bin" "$target.tmp.$$" 2>/dev/null || cp "$bin" "$target.tmp.$$"; } && chmod 755 "$target.tmp.$$" && mv "$target.tmp.$$" "$target"
    fi
    mkdir -p "$conf"
    if [ -e "$orig" ]; then printf '%s\n' "$orig" > "$conf/real-lein"; else rm -f "$conf/real-lein"; fi
    echo "installed $target; real lein: $(cat "$conf/real-lein" 2>/dev/null || echo 'first lein script later on PATH')" ;;
  uninstall)
    ours || { echo "$target is not leinlaunch (replaced by a lein upgrade?); nothing changed" >&2; exit 1; }
    rm "$target"
    if [ -e "$orig" ] || [ -L "$orig" ]; then mv "$orig" "$target"; fi
    rm -f "$conf/real-lein"
    echo "removed leinlaunch from $dir" ;;
  status)
    if ours; then echo "installed at $target"; else echo "not installed at $target"; fi ;;
  *) echo "usage: sh install.sh install|uninstall|status [DIR]" >&2; exit 2 ;;
esac
