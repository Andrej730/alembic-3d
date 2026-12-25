#!/usr/bin/env bash
# Builds the Alembic command-line tools (abcls, abctree, abcdiff, abcecho,
# abcechobounds, abcstitcher, abcconvert) as self-contained executables and
# packages them for the GitHub Release.
#
# Imath, HDF5 and zlib are linked statically, so the archive has no runtime
# dependencies. HDF5 is needed by abcconvert and to read old HDF5 .abc files.
#
# Usage: build_tools.sh <platform-name>     e.g. build_tools.sh linux-x64
#   WORK_DIR   scratch directory  (default: build/tools)
#   OUT_DIR    archive directory  (default: dist)
set -euo pipefail

PLATFORM="${1:?usage: build_tools.sh <platform-name>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="${WORK_DIR:-$ROOT/build/tools}"
OUT_DIR="${OUT_DIR:-$ROOT/dist}"

IMATH_VERSION=3.1.12
IMATH_SHA256=8a1bc258f3149b5729c2f4f8ffd337c0e57f09096e4ba9784329f40c4a9035da
HDF5_VERSION=1.14.6
HDF5_SHA256=e4defbac30f50d64e1556374aa49e574417c9e72c6b1de7a4ff88c4b1bea6e9b
ZLIB_VERSION=1.3.1
ZLIB_SHA256=9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23

TOOLS=(abcls abctree abcdiff abcecho abcechobounds abcstitcher abcconvert)
VERSION=$(sed -nE 's/^PROJECT\(Alembic VERSION ([0-9.]+)\).*/\1/p' "$ROOT/CMakeLists.txt")

mkdir -p "$WORK_DIR" "$OUT_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
EXE=""
case "$(uname -s)" in
    MINGW*|MSYS*)
        EXE=".exe"
        # CMake needs C:/ style paths.
        ROOT="$(cygpath -m "$ROOT")"
        WORK_DIR="$(cygpath -m "$WORK_DIR")"
        OUT_DIR="$(cygpath -m "$OUT_DIR")"
        ;;
esac
DEPS="$WORK_DIR/deps"
# A bare "--parallel" makes GNU make start unlimited jobs, which runs CI
# machines out of memory.
JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu)"

fetch() {  # name url sha256
    curl -fsSL --retry 3 "$2" -o "$WORK_DIR/$1.tar.gz"
    echo "$3  $WORK_DIR/$1.tar.gz" | { sha256sum -c - 2>/dev/null || shasum -a 256 -c -; }
    rm -rf "${WORK_DIR:?}/$1" "$WORK_DIR/$1-src" && mkdir -p "$WORK_DIR/$1-src"
    # Relative path: GNU tar reads "C:/..." as a remote host.
    (cd "$WORK_DIR" && tar -xzf "$1.tar.gz" -C "$1-src" && mv "$1-src"/*/ "$1")
}

build() {  # name source-dir [cmake args...]
    local name="$1" src="$2"; shift 2
    cmake -S "$src" -B "$WORK_DIR/build-$name" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$DEPS" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_PREFIX_PATH="$DEPS" \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_POLICY_DEFAULT_CMP0091=NEW \
        -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded \
        "$@"
    cmake --build "$WORK_DIR/build-$name" --config Release --parallel "$JOBS"
    cmake --install "$WORK_DIR/build-$name" --config Release
}

fetch zlib "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.gz" "$ZLIB_SHA256" &
fetch imath "https://github.com/AcademySoftwareFoundation/Imath/archive/refs/tags/v$IMATH_VERSION.tar.gz" "$IMATH_SHA256" &
fetch hdf5 "https://github.com/HDFGroup/hdf5/releases/download/hdf5_$HDF5_VERSION/hdf5-$HDF5_VERSION.tar.gz" "$HDF5_SHA256" &
for job in $(jobs -p); do wait "$job"; done

# zlib always builds a shared library too: remove it so only the static one is
# left to link against.
build zlib "$WORK_DIR/zlib" -DZLIB_BUILD_EXAMPLES=OFF
rm -f "$DEPS"/lib/libz.so* "$DEPS"/lib/libz*.dylib "$DEPS"/lib/zlib.lib "$DEPS"/bin/zlib*.dll
if [ -f "$DEPS/lib/zlibstatic.lib" ]; then
    ZLIB_LIB="$DEPS/lib/zlibstatic.lib"
else
    ZLIB_LIB="$DEPS/lib/libz.a"
fi
ZLIB_ARGS=(-DZLIB_INCLUDE_DIR="$DEPS/include" -DZLIB_LIBRARY="$ZLIB_LIB")

build imath "$WORK_DIR/imath" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF -DPYTHON=OFF

build hdf5 "$WORK_DIR/hdf5" "${ZLIB_ARGS[@]}" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_TESTING=OFF \
    -DHDF5_BUILD_TOOLS=OFF -DHDF5_BUILD_EXAMPLES=OFF -DHDF5_BUILD_HL_LIB=OFF \
    -DHDF5_BUILD_CPP_LIB=OFF -DHDF5_BUILD_FORTRAN=OFF \
    -DHDF5_ENABLE_Z_LIB_SUPPORT=ON -DHDF5_ENABLE_SZIP_SUPPORT=OFF

build alembic "$ROOT" "${ZLIB_ARGS[@]}" \
    -DCMAKE_INSTALL_PREFIX="$WORK_DIR/install" \
    -DHDF5_ROOT="$DEPS" -DUSE_HDF5=ON -DUSE_STATIC_HDF5=ON \
    -DCMAKE_SKIP_RPATH=ON -DALEMBIC_SHARED_LIBS=OFF -DUSE_BINARIES=ON -DUSE_TESTS=OFF

# Smoke test: every tool has to run, and a round trip through both file formats
# has to work.
BIN="$WORK_DIR/install/bin"
TEST="$WORK_DIR/smoke"
rm -rf "$TEST" && mkdir -p "$TEST"
CUBE="$ROOT/prman/Tests/testdata/cube.abc"
"$BIN/abcconvert$EXE" -force -toOgawa "$CUBE" "$TEST/ogawa.abc"
"$BIN/abcconvert$EXE" -force -toHDF "$TEST/ogawa.abc" "$TEST/hdf.abc"
"$BIN/abcconvert$EXE" -force -toOgawa "$TEST/hdf.abc" "$TEST/back.abc"
"$BIN/abcconvert$EXE" -force -toOgawa "$TEST/ogawa.abc" "$TEST/copy.abc"
cmp "$TEST/ogawa.abc" "$TEST/copy.abc"
# HDF5 does not keep the property order, so compare the sorted listings.
for f in ogawa back; do
    "$BIN/abcecho$EXE" "$TEST/$f.abc" | grep -E 'Object|Property' | sort > "$TEST/$f.txt"
done
test -s "$TEST/ogawa.txt"
cmp "$TEST/ogawa.txt" "$TEST/back.txt"
"$BIN/abcls$EXE" -r "$TEST/hdf.abc"
"$BIN/abctree$EXE" -a "$TEST/ogawa.abc"
# abcdiff only reads Ogawa files, and exits with 0 even on errors.
DIFF="$("$BIN/abcdiff$EXE" "$TEST/ogawa.abc" "$TEST/copy.abc" "$TEST/diff.abc" 2>&1)"
echo "$DIFF"
if grep -qi error <<< "$DIFF"; then exit 1; fi
"$BIN/abcechobounds$EXE" "$TEST/ogawa.abc" 0
# Stitching needs files with different frame ranges: only check that it starts.
STITCH="$("$BIN/abcstitcher$EXE" 2>&1 || true)"
grep -q USAGE <<< "$STITCH"

# Package.
NAME="alembic-tools-$VERSION-$PLATFORM"
rm -rf "${WORK_DIR:?}/$NAME" && mkdir -p "$WORK_DIR/$NAME/licenses"
for tool in "${TOOLS[@]}"; do cp "$BIN/$tool$EXE" "$WORK_DIR/$NAME/"; done
cp "$ROOT/LICENSE.txt" "$WORK_DIR/$NAME/licenses/Alembic.txt"
cp "$WORK_DIR/imath/LICENSE.md" "$WORK_DIR/$NAME/licenses/Imath.md"
cp "$WORK_DIR/hdf5/COPYING" "$WORK_DIR/$NAME/licenses/HDF5.txt"
cp "$WORK_DIR/zlib/LICENSE" "$WORK_DIR/$NAME/licenses/zlib.txt"
cd "$WORK_DIR"
if [ -n "$EXE" ]; then
    rm -f "$OUT_DIR/$NAME.zip"
    7z a -tzip "$OUT_DIR/$NAME.zip" "$NAME"
else
    strip "$NAME"/abc*
    tar -czf "$OUT_DIR/$NAME.tar.gz" "$NAME"
fi
ls -l "$OUT_DIR"
