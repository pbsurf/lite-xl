#!/bin/bash
# Build Lite XL's macOS release package with the CMake build, as release.yml's build_macos
# job does:
#
#   lite-xl-<version>-macos-<arch>.zip   Lite XL.app (arch: arm64, x86_64 or universal)
#
# The .app is the macOS form of the portable package: self-contained, with the data dir in
# Contents/Resources. SDL, FreeType, PCRE2 and Lua are built in statically, as everywhere but
# Linux. The app is signed ad hoc only (not with a Developer ID, nor notarized): a downloaded
# copy needs "Open" from Finder's context menu the first time, or
# `xattr -dr com.apple.quarantine "Lite XL.app"`.
#
# Usage: scripts/release-macos.sh [--version VERSION] [--arch arm64|x86_64|universal]
#                                 [--min-macos X.Y] [--debug]
# The arch defaults to this Mac's; another is cross-compiled.
set -e

if [ ! -e "src/api/api.h" ]; then
  echo "Please run this script from the root directory of Lite XL."; exit 1
fi

usage="usage: $0 [--version VERSION] [--arch arm64|x86_64|universal] [--min-macos X.Y] [--debug]"
version=""
arch="$(uname -m)"
min_macos="11.0"
while [[ $# -gt 0 ]]; do
  case $1 in
    -v|--version) version="-$2"; shift 2 ;;
    -a|--arch) arch="$2"; shift 2 ;;
    --min-macos) min_macos="$2"; shift 2 ;;
    --debug) set -x; shift ;;
    *) echo "$usage" >&2; exit 1 ;;
  esac
done
case $arch in
  arm64|x86_64) osx_archs="$arch" ;;
  universal) osx_archs="arm64;x86_64" ;;
  *) echo "$usage" >&2; exit 1 ;;
esac

build_dir="build-release-macos-$arch"
generator=()
if command -v ninja >/dev/null; then generator=(-G Ninja); fi

cmake -S . -B "$build_dir" "${generator[@]}" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON \
  -DCMAKE_OSX_ARCHITECTURES="$osx_archs" -DCMAKE_OSX_DEPLOYMENT_TARGET="$min_macos" \
  -DLITE_SYSTEM_SDL=OFF -DLITE_SYSTEM_FREETYPE=OFF -DLITE_SYSTEM_PCRE2=OFF \
  -DLITE_LPM=OFF -DLITE_MACOS_BUNDLE=ON
# every target: the install has our add-ons' native modules (libterminal, hunspell) in
# Contents/Resources/addons
cmake --build "$build_dir" --parallel

app="Lite XL.app"
rm -rf "$app"
cmake --install "$build_dir" --prefix "$(pwd)/$app" --strip

# Stripping voids the linker's ad hoc signatures, and Apple silicon runs no unsigned code:
# sign each Mach-O file (the native modules in Resources aren't reached by the bundle's own
# signature), then the bundle.
while IFS= read -r -d '' f; do
  if file -b "$f" | grep -q '^Mach-O'; then
    codesign --force -s - "$f"
  fi
done < <(find "$app/Contents" -type f -print0)
codesign --force -s - "$app"
codesign --verify --deep --strict "$app"

# the binary's architectures, as a check that the build made what was asked
lipo -archs "$app/Contents/MacOS/lite-xl"

name="lite-xl$version-macos-$arch"
rm -f "$name.zip"
# ditto, as Finder's "Compress": keeps the bundle's symlinks, permissions and signatures
ditto -c -k --keepParent "$app" "$name.zip"
echo "Created $name.zip"
