#!/bin/sh
# stand-in for the image tool: stand-in.sh check|start|build PLAN IMAGEDIR
# records each call in $STAND_LOG; STAND_FAIL=check|build makes that step fail
echo "$1 plan=$2 dir=$3 cwd=$(pwd) pid=$$" >> "$STAND_LOG"
case $1 in
  check) [ "$STAND_FAIL" = check ] && { echo "stand-in told to fail" >&2; exit 1; }
         [ -f "$3/image" ] || { echo "no image built yet" >&2; exit 1; } ;;
  start) echo "STAND-IN START $(basename "$3")" ;;
  build) sleep "${STAND_BUILD_SECONDS:-0}"; [ "$STAND_FAIL" = build ] && exit 1
         : > "$3/image.tmp" && mv "$3/image.tmp" "$3/image"; echo "built dir=$3" >> "$STAND_LOG" ;;
esac
