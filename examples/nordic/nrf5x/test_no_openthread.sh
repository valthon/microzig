#!/usr/bin/env bash
set -euo pipefail

zig=$1
packages=${ZIG_LOCAL_PKG_DIR:-$PWD/zig-pkg}
packages=$(realpath "$packages")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/rcp-opt-in.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/packages"
script_dir=$(cd -- "$(dirname -- "$0")" && pwd)
upstream=$(awk -F'"' '
    /[.]openthread = [.]\{/ { found = 1 }
    found && /[.]hash =/ { print $2; exit }
' "$script_dir/../../../modules/openthread/build.zig.zon")
test -n "$upstream"
for package in "$packages"/*; do
    if [[ ${package##*/} == "$upstream" ]]; then continue; fi
    ln -s "$package" "$scratch/packages/"
done
export ZIG_LOCAL_PKG_DIR="$scratch/packages" ZIG_GLOBAL_CACHE_DIR="$scratch/global"
"$zig" build --system "$scratch/packages" \
    -Dexample=xiao_nrf52840_sense_blinky -Doptimize=ReleaseSmall --prefix "$scratch/out"
(cd "$script_dir/../../../port/nordic/nrf5x" && "$zig" build --system "$scratch/packages")
