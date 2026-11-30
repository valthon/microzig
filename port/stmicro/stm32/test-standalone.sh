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
# The archive excludes the core, drivers, and examples used by the USB host suites.
git -C "$root" archive "$revision" port/stmicro/stm32 build-internals \
    tools/{regz,uf2,esp-image,flags,dfu} modules/virtual-io |
    tar -xf - -C "$fixture"
cd "$fixture/port/stmicro/stm32"
export TMPDIR="$fixture"

check_test_step() {
    local description=$1 expected=$2 actual=standalone suite
    local log="$fixture/test.log"

    printf '%s\n' "$description"
    if ! "$zig" build test --cache-dir "$fixture/cache" --summary all --color off > "$log" 2>&1; then
        cat "$log"
        return 1
    fi
    if grep -Eq '^[+`]- run test stm32-hal( |$)' "$log"; then
        actual=hal
    fi
    for suite in ll cdc hid; do
        if grep -Eq '^[+`]- run test stm32f103-usb-'"$suite"'( |$)' "$log"; then
            actual="$actual+usb-$suite"
        fi
    done
    if [[ "$actual" != "$expected" ]]; then
        cat "$log"
        printf 'Expected %s test graph, got %s\n' "$expected" "$actual" >&2
        return 1
    fi
    grep '^Build Summary:' "$log"
}

check_test_step 'Checkout sources absent' standalone
git -C "$root" archive "$revision" core drivers | tar -xf - -C "$fixture"
check_test_step 'Core and drivers restored' hal
git -C "$root" archive "$revision" examples/stmicro/stm32/src/stm32f1xx/{usb_cdc,usb_hid}.zig |
    tar -xf - -C "$fixture"
check_test_step 'All checkout sources restored' hal+usb-ll+usb-cdc+usb-hid

for source in core/src/microzig.zig drivers/src/root.zig \
    examples/stmicro/stm32/src/stm32f1xx/{usb_cdc,usb_hid}.zig; do
    expected=standalone
    if [[ "$source" == examples/* ]]; then
        expected=hal
    fi
    mv "$fixture/$source" "$fixture/removed-source"
    check_test_step "$source removed" "$expected"
    mv "$fixture/removed-source" "$fixture/$source"
    check_test_step "$source restored" hal+usb-ll+usb-cdc+usb-hid
done
