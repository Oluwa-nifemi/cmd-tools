#!/usr/bin/env bash
# Builds cljfmt-fast (needs Rust) and kondo-inc (downloads GraalVM and the clj-kondo source;
# needs a C toolchain) and installs them with fastfmt and fastlint into ~/.local/bin.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=$HOME/.local/bin
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp -R "$here/cljfmt-fast" "$here/kondo-inc" "$tmp/" # build outside the checkout
sh "$tmp/cljfmt-fast/build.sh" "$bin"
"$tmp/kondo-inc/build.sh"
cp "$tmp/kondo-inc/build/kondo-inc" "$here/bin/fastfmt" "$here/bin/fastlint" "$bin/"
chmod +x "$bin/kondo-inc" "$bin/fastfmt" "$bin/fastlint"
echo "installed into $bin: cljfmt-fast kondo-inc fastfmt fastlint"
