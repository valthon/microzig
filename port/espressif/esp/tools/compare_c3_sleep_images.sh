#!/usr/bin/env bash
# Compare Git trees at one source path and rebuild the baseline independently.
set -euo pipefail
shopt -s nullglob
if [[ $# != 2 ]]; then
    echo "usage: $0 BASE TIP" >&2
    exit 2
fi
repo=$(git -C "$(dirname -- "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
base=$(git -C "$repo" rev-parse --verify --end-of-options "$1^{tree}")
tip=$(git -C "$repo" rev-parse --verify --end-of-options "$2^{tree}")
zig=$(command -v "${ZIG:-zig}")
[[ "$zig" == /* ]] || zig=$PWD/$zig
if [[ $("$zig" version) != 0.17.1 ]]; then
    echo "C3 sleep image comparison requires Zig 0.17.1" >&2
    exit 2
fi

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/c3-images.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export TMPDIR=$scratch
export ZIG_LOCAL_CACHE_DIR=$scratch/local
export ZIG_GLOBAL_CACHE_DIR=$scratch/global
tree=$scratch/tree
mkdir -- "$tree"
git -C "$repo" archive "$base" | tar -x -C "$tree"

build() (
    # Zig records cache paths in DWARF, and ESP images hash the whole ELF.
    rm -rf -- "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR"
    mkdir -- "$ZIG_LOCAL_CACHE_DIR" "$ZIG_GLOBAL_CACHE_DIR" "$scratch/install"
    cd "$tree/examples/espressif/esp"
    # Keep the traversal seed and install prefix identical across builds.
    local args=(--seed=0 -Doptimize=ReleaseSmall --prefix "$scratch/install")
    if [[ -n ${C3_SLEEP_COMPARE_EXAMPLE:-} ]]; then args+=("-Dexample=$C3_SLEEP_COMPARE_EXAMPLE"); fi
    "$zig" build "${args[@]}"
    mv -- "$scratch/install" "$scratch/$1"
)

declare -A elf_hash_variation=()
# Space-separated globs of installed names the tip is expected to change.
read -r -a expect_changed <<< "${C3_SLEEP_COMPARE_EXPECT_CHANGED:-}"
expected_change() {
    local pattern
    [[ $1 == comparison ]] || return 1
    for pattern in "${expect_changed[@]}"; do
        # shellcheck disable=SC2053
        if [[ $2 == $pattern ]]; then
            printf '%s: expected change in %s\n' "$1" "$2"
            return 0
        fi
    done
    return 1
}
compare() {
    local before=$scratch/$1/firmware after=$scratch/$2/firmware phase=$3
    local file name errors=0 files=("$before"/*)
    if (( ${#files[@]} == 0 )); then
        echo "$phase: no baseline firmware in $before" >&2
        return 1
    fi
    for file in "${files[@]}"; do
        [[ -f $file ]] || continue
        name=${file##*/}
        if [[ ! -f "$after/$name" ]]; then
            printf '%s: missing %s\n' "$phase" "$name" >&2
            errors=1
        elif [[ $name == *.elf ]]; then
            if ! python3 "$repo/port/espressif/esp/tools/compare_elf_alloc.py" "$file" "$after/$name" &&
                ! expected_change "$phase" "$name"; then
                printf '%s: allocated ELF sections differ in %s\n' "$phase" "$name" >&2
                errors=1
            fi
        elif cmp -s -- "$file" "$after/$name"; then
            printf '%s: byte-identical %s\n' "$phase" "$name"
        elif [[ $name == *.bin ]] &&
            { [[ $phase == determinism ]] || [[ ${elf_hash_variation[$name]:-} == yes ]]; } &&
            python3 "$repo/port/espressif/esp/tools/verify_sleep_image.py" "$file" "$after/$name"; then
            printf '%s: verified ELF hash and dependent metadata in %s\n' "$phase" "$name"
            if [[ $phase == determinism ]]; then elf_hash_variation[$name]=yes; fi
        elif expected_change "$phase" "$name"; then
            :
        else
            printf '%s: bytes differ in %s\n' "$phase" "$name" >&2
            errors=1
        fi
    done
    for file in "$after"/*; do
        name=${file##*/}
        [[ -f $file && ! -f "$before/$name" ]] || continue
        if [[ $phase == comparison && $name == esp32_c3_selftest_sleep_c3_deep_* ]]; then continue; fi
        printf '%s: unexpected %s\n' "$phase" "$name" >&2
        errors=1
    done
    return "$errors"
}

build base
build repeat
compare base repeat determinism
rm -rf -- "$tree"
mkdir -- "$tree"
git -C "$repo" archive "$tip" | tar -x -C "$tree"
build tip
compare base tip comparison
