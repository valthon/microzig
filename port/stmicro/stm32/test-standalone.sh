#!/usr/bin/env bash
set -euo pipefail

# Usage: bash test-standalone.sh /absolute/path/to/zig [revision]
zig=${1:?pass the absolute path to the Zig executable}
revision=${2:-HEAD}
root=$(git -C "$(dirname -- "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)

mkdir -p "$root/zig-out"
fixture=$(mktemp -d "$root/zig-out/stm32-standalone.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT

# Include the manifest's local build-tool dependencies alongside the port.
# The archive excludes the core and drivers packages used by the HAL host suite.
git -C "$root" archive "$revision" port/stmicro/stm32 build-internals \
    tools/{regz,uf2,esp-image,flags,dfu} modules/virtual-io |
    tar -xf - -C "$fixture"
cd "$fixture/port/stmicro/stm32"
export TMPDIR="$fixture"

check_test_step() {
    local description=$1 expected=$2 actual=standalone
    local log="$fixture/test.log"

    printf '%s\n' "$description"
    if ! "$zig" build test --cache-dir "$fixture/cache" --summary all --color off > "$log" 2>&1; then
        cat "$log"
        return 1
    fi
    if grep -q '^+- run test ' "$log"; then
        actual=checkout
    fi
    if [[ "$actual" != "$expected" ]]; then
        cat "$log"
        printf 'Expected %s test graph, got %s\n' "$expected" "$actual" >&2
        return 1
    fi
    grep '^Build Summary:' "$log"
}

check_test_step 'Both packages absent' standalone
git -C "$root" archive "$revision" core drivers | tar -xf - -C "$fixture"
check_test_step 'Both packages restored' checkout

for source in core/src/microzig.zig drivers/src/root.zig; do
    mv "$fixture/$source" "$fixture/removed-source"
    check_test_step "$source removed" standalone
    mv "$fixture/removed-source" "$fixture/$source"
    check_test_step "$source restored" checkout
done
