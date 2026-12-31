#!/bin/sh
# Acceptance gate for kondo-inc. See gate/main.py --help.
here=$(cd "$(dirname "$0")" && pwd) || exit 2
if [ ! -d "$here/gate" ] && [ -f "$here/result-src.tar.gz" ]; then
  # delivered next to the source archive: unpack it and test the delivered binary
  tar -xzf "$here/result-src.tar.gz" -C "$here" || exit 2
  if [ -z "$KONDO_INC" ] && [ ! -x "$here/kondo-inc/build/kondo-inc" ] &&
     [ "$(uname -sm)" = "Linux x86_64" ]; then
    # copied, because the delivered file may have lost its executable bit
    mkdir -p "$here/kondo-inc/build" &&
      cp "$here/kondo-inc-linux-x86_64" "$here/kondo-inc/build/kondo-inc" &&
      chmod +x "$here/kondo-inc/build/kondo-inc" || exit 2
  fi
  here=$here/kondo-inc
fi
exec python3 "$here/gate/main.py" "$@"
