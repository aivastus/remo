#!/bin/sh
# Usage: run-mac.sh [path/to/base] [+engine commands ...]
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
work=${BFG_WORK:-"$root/../doom3-bfg-mac"}
base=${BFG_BASE:-"$work/game/base"}
case ${1:-} in
    ''|+*) ;;
    *) base=$1; shift ;;
esac
if [ ! -x "$work/build/RBDoom3BFG" ]; then
    echo "Run tools/bfg/build-mac.sh first." >&2
    exit 1
fi
if [ ! -d "$base" ] || [ "$(basename "$base")" != base ] || \
   [ -z "$(find "$base/" -maxdepth 1 -iname '*.resources' -print -quit)" ]; then
    echo "Missing DOOM 3 BFG Edition resources in $base" >&2
    echo "Pass the retail base directory as the first argument or set BFG_BASE." >&2
    exit 2
fi
game=$(CDPATH= cd -- "$(dirname "$base")" && pwd)
cd "$work"
exec "$PWD/build/RBDoom3BFG" +set fs_basepath "$game" +set fs_savepath "$PWD/run" \
    +set r_fullscreen 0 +set r_windowWidth 1920 +set r_windowHeight 1080 \
    +set r_antiAliasing 0 +set r_useShadowMapping 0 +set r_useSSAO 0 \
    +set r_useFilmicPostProcessing 0 +set com_skipIntroVideos 1 "$@"
