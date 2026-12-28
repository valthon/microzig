#!/usr/bin/env bash
set -euo pipefail

zig=$1
packages=${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}
packages=$(realpath "$packages")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/rcp-opt-in.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/packages"
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
mapfile -t excluded < <(awk -F'"' '/[.]hash =/ { print $2 }' "$script_dir/../../../modules/openthread/build.zig.zon")
test "${#excluded[@]}" -eq 2
for package in "$packages"/*; do
    if [[ ${package##*/} == "${excluded[0]}" || ${package##*/} == "${excluded[1]}" ]]; then continue; fi
    ln -s "$package" "$scratch/packages/"
done
export ZIG_LOCAL_PKG_DIR="$scratch/packages" ZIG_GLOBAL_CACHE_DIR="$scratch/global"
"$zig" build --system "$scratch/packages" -Dexample=blinky -Doptimize=ReleaseSmall --prefix "$scratch/out"
