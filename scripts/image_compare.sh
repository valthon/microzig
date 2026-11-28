#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob
export LC_ALL=C

fail() {
    printf 'image_compare: %s\n' "$*" >&2
    exit 1
}

if (( $# != 2 )); then
    fail "usage: $0 BASE HEAD"
fi

repo=$(git -C "$(dirname -- "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
base=$(git -C "$repo" rev-parse --verify --end-of-options "$1^{commit}")
head=$(git -C "$repo" rev-parse --verify --end-of-options "$2^{commit}")
[[ "$base" != "$head" ]] || fail "BASE and HEAD resolve to the same commit ($base)"
zig=$(command -v "${ZIG:-zig}") || fail "Zig executable not found"
zig=$(realpath -- "$zig")

# Keys are example selectors, before ESP adds the chip or board prefix.
declare -Ar excluded=(
    [xiao_nrf52840_sense_selftest_ieee802154]='IEEE 802.15.4 radio self-test'
    [xiao_nrf52840_sense_selftest_p256]='BLE P-256 crypto self-test'
    [xiao_nrf52840_sense_selftest_ble]='nRF BLE bring-up self-test'
    [xiao_nrf52840_sense_selftest_ble_gate]='nRF BLE pairing gate'
    [selftest_ble_gate_peer]='ESP BLE pairing gate peer'
    [selftest_ble_hci]='BLE controller HCI self-test'
    [selftest_ble_smp]='BLE Security Manager self-test'
    [ble_scan]='BLE observer example'
    [ble_peripheral]='BLE peripheral example'
    [ble_central]='BLE central example'
    [compile_wifi]='Wi-Fi compile check'
    [selftest_wifi_softap_echo]='Wi-Fi access point echo self-test'
    [selftest_wifi_open_ap]='Wi-Fi open access point self-test'
    [selftest_wifi_modes]='Wi-Fi mode self-test'
    [selftest_wifi_tx_done]='Wi-Fi transmit completion self-test'
    [selftest_wifi_lifecycle]='Wi-Fi lifecycle self-test'
    [softap]='Wi-Fi access point example'
    [tcp_server]='TCP server over Wi-Fi'
    [selftest_espnow]='ESP-NOW self-test'
    [selftest_espnow_coex]='ESP-NOW and BLE coexistence self-test'
    [selftest_ieee802154_sec]='IEEE 802.15.4 security self-test'
    [selftest_ieee802154]='IEEE 802.15.4 radio self-test'
    [selftest_coex_wifi_ble]='Wi-Fi and BLE coexistence self-test'
    [selftest_coex_ble_peer]='BLE peer for the coexistence self-test'
)

mkdir -p -- "$repo/.zig-cache"
scratch=$(mktemp -d "$repo/.zig-cache/image-compare.XXXXXXXX")
checkout=$scratch/checkout
cleanup() {
    if [[ -f "$checkout/.git" ]]; then
        git -C "$repo" worktree remove --force "$checkout" || return 1
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export TMPDIR=$scratch

build_suite() {
    local side=$1 suite=$2 prefix=$scratch/$1/$2
    local selectors name radio_name file stem digest found
    local -a files
    local -A images=()

    cd -- "$checkout/examples/$suite"
    # Only read names from the example tables. ESP also installs its LP
    # images on every invocation, independent of -Dexample.
    selectors=$(sed -nE '
        /^    const (available_examples|examples|board_examples)[ :]/,/^    \};/ {
            s/.*\.name[[:space:]]*=[[:space:]]*"([[:alnum:]_-]+)".*/\1/p
        }
    ' build.zig | sort -u)
    for name in $selectors; do
        if [[ -v 'excluded[$name]' ]]; then
            printf 'SKIP %s %s/%s (%s)\n' "$side" "$suite" "$name" "${excluded[$name]}"
            continue
        fi
        # -Dexample matches substrings. Refuse a selector that would also
        # select a radio example declared in this build.
        for radio_name in $selectors; do
            if [[ -v 'excluded[$radio_name]' && "$radio_name" == *"$name"* ]]; then
                fail "$suite/$name also selects excluded example $radio_name"
            fi
        done
        if ! "$zig" build -Doptimize=ReleaseSmall "-Dexample=$name" --prefix "$prefix"; then
            fail "$side failed to build $suite/$name"
        fi
        found=false
        for file in "$prefix"/firmware/*; do
            stem=${file##*/}
            stem=${stem%.*}
            if [[ "$stem" == "$name" || "$stem" == *_"$name" ]]; then
                found=true
                break
            fi
        done
        "$found" || fail "$side built no image for $suite/$name"
    done

    files=("$prefix"/firmware/*)
    (( ${#files[@]} > 0 )) || fail "$side installed no images for $suite"
    # The build installs an ELF for debugging. When a target also installs a
    # board-format image, compare that image. ELF-only targets use their ELF.
    for file in "${files[@]}"; do
        if [[ "$file" != *.elf ]]; then
            images[${file%.*}]=1
        fi
    done
    for file in "${files[@]}"; do
        if [[ "$file" == *.elf && -v 'images[${file%.*}]' ]]; then
            continue
        fi
        digest=$(sha256sum < "$file")
        printf '%s/%s %s\n' "$suite" "${file##*/}" "${digest%% *}"
    done >> "$scratch/$side.hashes"
}

build_commit() {
    local side=$1 commit=$2
    printf 'Building %s %s\n' "$side" "$commit"
    # Reuse the source path so that ELF files can embed the same debug paths.
    git -C "$repo" worktree add --quiet --detach "$checkout" "$commit"
    build_suite "$side" nordic/nrf5x
    build_suite "$side" espressif/esp
    cd -- "$repo"
    git -C "$repo" worktree remove --force "$checkout"
}

build_commit BASE "$base"
build_commit HEAD "$head"

awk '
    NR == FNR { base[$1] = $2; next }
    { head[$1] = $2 }
    END {
        for (image in base) {
            if (!(image in head))
                print "MISSING HEAD", image
            else if (base[image] != head[image])
                print "DIFFER", image, base[image], head[image]
            else
                print "MATCH", image, base[image]
        }
        for (image in head)
            if (!(image in base))
                print "MISSING BASE", image
    }
' "$scratch/BASE.hashes" "$scratch/HEAD.hashes" | sort -k2 > "$scratch/verdicts"
cat -- "$scratch/verdicts"
[[ -s "$scratch/verdicts" ]] || fail "no images compared"
if grep -qv '^MATCH ' "$scratch/verdicts"; then
    fail "firmware images differ"
fi
