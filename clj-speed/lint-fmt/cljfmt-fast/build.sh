#!/bin/sh
# Builds cljfmt-fast on macOS (arm64, x86_64) and Linux. Needs only a Rust toolchain
# (https://rustup.rs, 1.82 or newer) and no network: there are no dependencies.
#
#   ./build.sh            result: ./cljfmt-fast
#   ./build.sh DIR        also installs it into DIR, e.g. ./build.sh ~/.local/bin
#
# If result-src.tar.gz lies beside the script and there is no Cargo.toml, it is unpacked first.
set -eu
cd "$(dirname "$0")"
if [ ! -f Cargo.toml ]; then
    tar xzf result-src.tar.gz
    cd cljfmt-fast
fi
command -v cargo >/dev/null 2>&1 || { echo "cargo not found: install Rust from https://rustup.rs" >&2; exit 1; }
cargo build --release
out="${CARGO_TARGET_DIR:-target}/release/cljfmt-fast"
cp "$out" ./cljfmt-fast
if [ $# -gt 0 ]; then
    mkdir -p "$1"
    cp "$out" "$1/cljfmt-fast"
fi
./cljfmt-fast --version
