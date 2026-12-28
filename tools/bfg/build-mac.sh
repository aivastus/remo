#!/bin/sh
# Build the pinned OpenGL reference port outside the kernel tree.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
work=${BFG_WORK:-"$root/../doom3-bfg-mac"}
revision=f81a8c1dd9b762774a233ba071837b2c7a374751
if [ "$(uname -sm)" != 'Darwin arm64' ]; then
    echo "Use a native Apple Silicon shell for this build." >&2
    exit 1
fi
al=${OPENAL_ROOT:-$(brew --prefix openal-soft)}
if [ ! -f "$al/lib/libopenal.dylib" ]; then
    echo "Install openal-soft with Homebrew or set OPENAL_ROOT." >&2
    exit 1
fi
mkdir -p "$work"
cd "$work"
if [ ! -e engine ]; then
    git clone --depth 1 --branch v1.4.0 https://github.com/RobertBeckebans/RBDOOM-3-BFG.git engine
fi
if [ "$(git -C engine rev-parse HEAD)" != "$revision" ]; then
    echo "Existing engine is not v1.4.0. Choose a fresh BFG_WORK directory." >&2
    exit 1
fi
patch="$root/tools/bfg/mac-reference.patch"
if ! git -C engine apply --unidiff-zero --reverse --check "$patch" 2>/dev/null; then
    if ! git -C engine diff --quiet HEAD -- doomclassic/doom/i_sound_openal.cpp \
            neo/framework/Common_demos.cpp neo/sound/OpenAL/AL_SoundHardware.cpp; then
        echo "Engine audio or replay files have other edits. Use a fresh BFG_WORK." >&2
        exit 1
    fi
    git -C engine apply --unidiff-zero "$patch"
fi
patch="$root/tools/bfg/export.patch"
if ! git -C engine apply --unidiff-zero --reverse --check "$patch" 2>/dev/null; then
    git -C engine diff --quiet HEAD -- neo/renderer/tr_frontend_main.cpp
    git -C engine apply --unidiff-zero "$patch"
fi
cmake -S engine/neo -B build -G Ninja \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DOPENAL_LIBRARY="$al/lib/libopenal.dylib" -DOPENAL_INCLUDE_DIR="$al/include" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$(sw_vers -productVersion | cut -d. -f1).0" \
    -DUSE_PRECOMPILED_HEADERS=OFF -DUSE_SYSTEM_LIBPNG=ON -DUSE_SYSTEM_ZLIB=ON \
    -DSDL2=ON -DFFMPEG=OFF -DBINKDEC=ON -DUSE_VULKAN=OFF -DUSE_INTRINSICS_SSE=OFF
cmake --build build --parallel "${BFG_JOBS:-6}"
file build/RBDoom3BFG
# The save path also acts as a loose-file overlay for port-specific shaders.
# Preserve any existing configs, shader edits and saves.
mkdir -p run/base
rsync -a --ignore-existing engine/base/ run/base/
