#!/bin/bash
# Build lite-xl and run it from the source tree, with a separate user dir.
#
# The build makes <build>/data, the data dir with links into data/ (cmake/MakeRunTree.cmake),
# so Lua edits take effect on restart. lite-xl finds its data dir relative to the real
# executable path (<prefix>/bin -> <prefix>/share/lite-xl), so this runs a copy of the
# binary in a prefix, build/run, whose share/lite-xl is a link to <build>/data. The build
# (CMakeLists.txt) is configured on the first run, and runs CMAKE_BUILD_PARALLEL_LEVEL jobs
# (default 2).
#
# Usage: scripts/run.sh [lite-xl args...]     e.g. scripts/run.sh ~/projects/foo
#
# Environment:
#   LITE_BUILD    CMake build dir (default: build/; e.g. build-prof/ for profiling)
#   LITE_BUILD_TYPE  CMAKE_BUILD_TYPE when configuring it (default: RelWithDebInfo)
#   LITE_USERDIR  user config dir (default: user/ next to this repo)
#   LITE_CLANGD   clangd for the lsp plugin (default: unset; the user config then
#                 takes clangd from PATH, e.g. apt's clangd)
set -e

src=$(dirname "$(dirname "$(readlink -f "$0")")")
build=${LITE_BUILD:-$src/build}
prefix=$build/run

if [ ! -f "$build/CMakeCache.txt" ]; then
  # a build.ninja without a CMakeCache.txt: left from the meson build this repo had
  if [ -e "$build/build.ninja" ]; then
    echo "$build is an old meson build dir; remove it (or set LITE_BUILD)" >&2
    exit 1
  fi
  # compile_commands.json: clangd finds it in build/
  cmake -S "$src" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE="${LITE_BUILD_TYPE:-RelWithDebInfo}" \
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON >&2
fi
: "${CMAKE_BUILD_PARALLEL_LEVEL:=2}"
export CMAKE_BUILD_PARALLEL_LEVEL
cmake --build "$build" >&2

mkdir -p "$prefix/bin" "$prefix/share"
# copy then rename so this works while another instance is running; only when
# changed, so running instances keep a binary on disk (perf, gdb need it)
if ! cmp -s "$build/lite-xl" "$prefix/bin/lite-xl"; then
  cp "$build/lite-xl" "$prefix/bin/lite-xl.new"
  mv -f "$prefix/bin/lite-xl.new" "$prefix/bin/lite-xl"
fi
# (a directory of links made by an earlier run.sh: replaced)
[ -d "$prefix/share/lite-xl" ] && [ ! -L "$prefix/share/lite-xl" ] && rm -r "$prefix/share/lite-xl"
ln -sfn "$build/data" "$prefix/share/lite-xl"
rm -f "$prefix/bin/addons"   # (a link an earlier run.sh made)

: "${LITE_USERDIR:=$(dirname "$src")/user}"
export LITE_USERDIR

exec "$prefix/bin/lite-xl" "$@"
