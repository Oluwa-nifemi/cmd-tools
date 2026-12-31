#!/bin/sh
# Pretends to be kondo-inc: runs stock with a new empty cache dir. Used to
# validate the gate itself. STOCK must point at the stock binary.
d=$(mktemp -d "${TMPDIR:-/tmp}/kondo-empty.XXXXXX") || exit 2
"${STOCK:?STOCK is not set}" "$@" --cache-dir "$d"
rc=$?
rm -rf "$d"
exit $rc
