#!/usr/bin/env bash
# Builds build/kondo-inc (native binary) and build/kondo-inc.jar.
#
# Usage: ./build.sh        jar and native binary
#        ./build.sh jar    jar only
#
# Environment:
#   GRAALVM_HOME             use this GraalVM (25) instead of downloading one
#   KONDO_INC_BUILD_CACHE    download cache (default: ${XDG_CACHE_HOME:-~/.cache}/kondo-inc-build)
#   EXTRA_NATIVE_ARGS        extra native-image arguments, split on whitespace
#
# Needs bash, curl, tar, git, zip. native-image also needs a C toolchain and zlib
# headers (macOS: Xcode command line tools; Linux: gcc, zlib1g-dev or zlib-devel).

set -euo pipefail

VERSION=2026.04.15
COMMIT=220738b5bb45ffc8f96202e4b3ed283202b4ea16
STANDALONE_SHA=049c3803973d17a4ba4f977774fd1575f11a6b2aa82db1e25d4c84caa2853fde

die() { echo "build.sh: $*" >&2; exit 1; }
log() { echo "==> $*"; }

MODE=${1:-native}
case "$MODE" in native|jar) ;; *) die "usage: build.sh [jar]" ;; esac

ROOT=$(cd "$(dirname "$0")" && pwd)
if [ ! -d "$ROOT/src" ] && [ -f "$ROOT/result-src.tar.gz" ]; then
  # delivered next to the source archive: build in the unpacked tree
  tar -xzf "$ROOT/result-src.tar.gz" -C "$ROOT"
  ROOT=$ROOT/kondo-inc
fi
CACHE=${KONDO_INC_BUILD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/kondo-inc-build}
OUT=$ROOT/build
WORK=$OUT/work

for tool in curl tar git zip; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found"
done

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  else
    shasum -a 256 "$1" | cut -d ' ' -f 1
  fi
}

# fetch URL SHA256 DEST
fetch() {
  if [ -f "$3" ] && [ "$(sha256 "$3")" = "$2" ]; then return 0; fi
  log "downloading $1"
  curl -fL --retry 3 -sS -o "$3.part.$$" "$1"
  [ "$(sha256 "$3.part.$$")" = "$2" ] || die "checksum mismatch for $1"
  mv "$3.part.$$" "$3"
}

mkdir -p "$CACHE"
CACHE=$(cd "$CACHE" && pwd)

# GraalVM CE, same major version (25) as stock clj-kondo's release builds.
if [ -z "${GRAALVM_HOME:-}" ]; then
  GRAAL=25.0.2
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64|Linux-amd64)
      PLATFORM=linux-x64; SHA=e0be791c8fda4d03b6b0a0cb824fef3149736170057b3a515252b44419606af0 ;;
    Linux-aarch64|Linux-arm64)
      PLATFORM=linux-aarch64; SHA=b4580d9f223d0a4b3a1757e58b18ff4c1db950e67e105fc5cb741457d2384a71 ;;
    Darwin-arm64)
      PLATFORM=macos-aarch64; SHA=50201fb8e8e653e7a253d955877a6b6ad634b42e60c84f45df7e1bb51361635f ;;
    Darwin-x86_64)
      # 25.0.2 has no Intel macOS build
      GRAAL=25.0.1
      PLATFORM=macos-x64; SHA=a3d895b4cd1c783badbd277ec70409806bd4102fca0d2a60dbaeb0bab41aec30 ;;
    *) die "unsupported platform $(uname -s) $(uname -m); set GRAALVM_HOME" ;;
  esac
  GRAAL_DIR=$CACHE/graalvm-ce-$GRAAL-$PLATFORM
  if [ ! -d "$GRAAL_DIR" ]; then
    NAME=graalvm-community-jdk-${GRAAL}_${PLATFORM}_bin.tar.gz
    fetch "https://github.com/graalvm/graalvm-ce-builds/releases/download/jdk-$GRAAL/$NAME" "$SHA" "$CACHE/$NAME"
    log "unpacking GraalVM"
    rm -rf "$GRAAL_DIR.part.$$"
    mkdir "$GRAAL_DIR.part.$$"
    tar -xzf "$CACHE/$NAME" -C "$GRAAL_DIR.part.$$"
    mv "$GRAAL_DIR.part.$$"/* "$GRAAL_DIR"
    rmdir "$GRAAL_DIR.part.$$"
    rm -f "$CACHE/$NAME"
  fi
  GRAALVM_HOME=$GRAAL_DIR
  if [ -d "$GRAAL_DIR/Contents/Home" ]; then GRAALVM_HOME=$GRAAL_DIR/Contents/Home; fi
fi
[ -x "$GRAALVM_HOME/bin/java" ] || die "no java in GRAALVM_HOME=$GRAALVM_HOME"
[ "$MODE" = jar ] || [ -x "$GRAALVM_HOME/bin/native-image" ] || die "no native-image in GRAALVM_HOME=$GRAALVM_HOME"
export GRAALVM_HOME
export JAVA_HOME=$GRAALVM_HOME

# clj-kondo source, verified by commit id
SOURCE=$CACHE/clj-kondo-$COMMIT
if [ ! -d "$SOURCE" ]; then
  log "cloning clj-kondo v$VERSION"
  rm -rf "$SOURCE.part.$$"
  git -c advice.detachedHead=false -c core.autocrlf=false clone -q --depth 1 -b "v$VERSION" \
    https://github.com/clj-kondo/clj-kondo "$SOURCE.part.$$"
  mv "$SOURCE.part.$$" "$SOURCE"
fi
[ "$(git -C "$SOURCE" rev-parse HEAD)" = "$COMMIT" ] || die "$SOURCE is not at commit $COMMIT"
[ -z "$(git -C "$SOURCE" status --porcelain)" ] || die "$SOURCE was modified; delete it and rebuild"

STANDALONE=$CACHE/clj-kondo-$VERSION-standalone.jar
fetch "https://github.com/clj-kondo/clj-kondo/releases/download/v$VERSION/clj-kondo-$VERSION-standalone.jar" \
  "$STANDALONE_SHA" "$STANDALONE"

rm -rf "$WORK" "$OUT/kondo-inc.jar" "$OUT/kondo-inc"
mkdir -p "$WORK/stage" "$WORK/classes"
cp -R "$SOURCE" "$WORK/clj-kondo"

for p in "$ROOT"/patches/*.patch; do
  [ -e "$p" ] || continue
  log "applying ${p##*/}"
  git -C "$WORK/clj-kondo" apply "$p" || die "patch does not apply: $p"
done

# Third-party classes only: all of clj-kondo's own namespaces are recompiled.
log "making deps jar"
cp "$STANDALONE" "$WORK/deps.jar"
zip -q -d "$WORK/deps.jar" 'clj_kondo/*' 'pod/borkdude/clj_kondo*'

for d in src parser inlined resources; do
  cp -R "$WORK/clj-kondo/$d/." "$WORK/stage/"
done
cp -R "$ROOT/src/." "$WORK/stage/"
find "$WORK/stage" -type f -name '*.java' >"$WORK/java-files"
find "$WORK/stage" -type f -name '*.java' -exec rm {} +
# Sources must be older than classes, or Clojure loads the source instead.
find "$WORK/stage" -type f -exec touch -t 200001010000 {} +

# javac reads the originals, since the staged copies were removed
if [ -s "$WORK/java-files" ]; then
  log "compiling Java"
  find "$ROOT/src" "$WORK/clj-kondo/src" "$WORK/clj-kondo/parser" "$WORK/clj-kondo/inlined" \
    -type f -name '*.java' -exec "$JAVA_HOME/bin/javac" -cp "$WORK/deps.jar" -d "$WORK/classes" {} +
fi

log "AOT compiling"
(
  cd "$WORK"
  CLJ_KONDO_NATIVE=true "$JAVA_HOME/bin/java" \
    -Dclojure.compiler.direct-linking=true \
    -Dclojure.spec.skip-macros=true \
    -Dclojure.compile.path=classes \
    -cp classes:stage:deps.jar \
    clojure.lang.Compile kondo-inc.main
)

log "assembling jar"
cp "$WORK/deps.jar" "$WORK/kondo-inc.jar"
"$JAVA_HOME/bin/jar" --update --file "$WORK/kondo-inc.jar" --main-class kondo_inc.main \
  -C "$WORK/stage" . -C "$WORK/classes" .
mv "$WORK/kondo-inc.jar" "$OUT/kondo-inc.jar"
log "wrote $OUT/kondo-inc.jar"

[ "$MODE" = native ] || exit 0

log "building native image"
set -f
# flags as in clj-kondo's script/compile
(
  cd "$WORK"
  "$GRAALVM_HOME/bin/native-image" \
    -jar "$OUT/kondo-inc.jar" \
    -H:+ReportExceptionStackTraces \
    --verbose \
    --no-fallback \
    -march=compatibility \
    -O1 \
    -H:+UnlockExperimentalVMOptions -H:InitialCollectionPolicy=BySpaceAndTime -R:MaxNewSize=1g \
    ${EXTRA_NATIVE_ARGS:-} \
    -o "$WORK/kondo-inc"
)
mv "$WORK/kondo-inc" "$OUT/kondo-inc"
log "wrote $OUT/kondo-inc"
