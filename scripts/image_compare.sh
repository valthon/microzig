#!/usr/bin/env bash
set -euo pipefail
shopt -s dotglob globstar nullglob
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
# Keep the name of a shim symlink while making relative paths usable after cd.
[[ "$zig" == /* ]] || zig=$PWD/$zig
objcopy=$(command -v "${LLVM_OBJCOPY:-llvm-objcopy}") || fail "llvm-objcopy not found (set LLVM_OBJCOPY)"
[[ "$objcopy" == /* ]] || objcopy=$PWD/$objcopy

# Patterns match installed image stems. ESP names carry a chip or board prefix.
declare -Ar excluded=(
    ["^xiao_nrf52840_sense_openthread_cli$"]='enhanced MAC uses shared key slots, seal history and probing'
    ["^esp32_(c6|h2)_(bench_coex_(register_ownership|shared_reset|startup_admission)|selftest_coex_(ble|wifi|wifi_ble)_ieee802154)$"]='uses the shared portable 802.15.4 core'
    ["(^|_)openthread_cli_(ftd|mtd|partitions)$"]='OpenThread command-line example'
    ["(^|_)thread_ble_commission(er|ing|ing_partitions)$"]='Thread commissioning over BLE example'
    ["(^|_)selftest_sha$"]='streaming SHA-256 accelerator self-test'
    ["(^|_)selftest_ecc$"]='P-256 security mode self-test'
    ["(^|_)selftest_rng$"]='SAR entropy source self-test'
    ["^((esp32_c6|esp32_h2|xiao_esp32_c6)_bench_sfd_service_latency_usj|esp32_c6_selftest_lp_ieee802154(_pmu)?)$"]='portable 802.15.4 build copies the whole HAL tree into a content-addressed path recorded in DWARF'
    ["(^|_)zigbee_"]='Zigbee package example or self-test'
    ["^xiao_nrf52840_sense_coex$"]='nRF BLE and IEEE 802.15.4 coexistence example'
    ["^xiao_nrf52840_sense_selftest_coex$"]='nRF coexistence bench self-test'
    ["(^|_)coex_154_peer$"]='IEEE 802.15.4 peer for the nRF coexistence bench'
    ["(^|_)coex_ble_central$"]='BLE central for the nRF coexistence bench'
    ["^xiao_nrf52840_sense_ieee802154_sniffer$"]='IEEE 802.15.4 USB sniffer example'
    ["^xiao_nrf52840_sense_selftest_ieee802154$"]='IEEE 802.15.4 radio self-test'
    ["^xiao_nrf52840_sense_selftest_ieee802154_passive$"]='IEEE 802.15.4 passive radio self-test'
    ["^xiao_nrf52840_sense_selftest_ieee802154_enhanced$"]='enhanced MAC self-test uses shared key slots, seal history and probing'
    ["^xiao_nrf52840_sense_selftest_p256$"]='BLE P-256 crypto self-test'
    ["^xiao_nrf52840_sense_selftest_ble$"]='nRF BLE bring-up self-test'
    ["^xiao_nrf52840_sense_selftest_ble_gate$"]='nRF BLE pairing gate'
    ["(^|_)selftest_ble_gate_peer$"]='ESP BLE pairing gate peer'
    ["(^|_)selftest_ble_hci$"]='BLE controller HCI self-test'
    ["(^|_)selftest_ble_smp$"]='BLE Security Manager self-test'
    ["(^|_)ble_scan$"]='BLE observer example'
    ["(^|_)ble_peripheral$"]='BLE peripheral example'
    ["(^|_)ble_central$"]='BLE central example'
    ["(^|_)compile_wifi$"]='Wi-Fi compile check'
    ["(^|_)selftest_wifi_softap_echo$"]='Wi-Fi access point echo self-test'
    ["(^|_)selftest_wifi_open_ap$"]='Wi-Fi open access point self-test'
    ["(^|_)selftest_wifi_modes$"]='Wi-Fi mode self-test'
    ["(^|_)selftest_wifi_tx_done$"]='Wi-Fi transmit completion self-test'
    ["(^|_)selftest_wifi_lifecycle$"]='Wi-Fi lifecycle self-test'
    ["(^|_)selftest_wifi_phy_i2c$"]='Wi-Fi PHY and I2C self-test'
    ["(^|_)softap$"]='Wi-Fi access point example'
    ["(^|_)tcp_server$"]='TCP server over Wi-Fi'
    ["(^|_)selftest_espnow$"]='ESP-NOW self-test'
    ["(^|_)selftest_espnow_coex$"]='ESP-NOW and BLE coexistence self-test'
    ["(^|_)selftest_ieee802154_sec$"]='IEEE 802.15.4 security self-test'
    ["(^|_)selftest_ieee802154$"]='IEEE 802.15.4 radio self-test'
    ["(^|_)selftest_ieee802154_iface$"]='IEEE 802.15.4 radio interface self-test'
    ["(^|_)selftest_ieee802154_timed(_peer|_ack(_ble|_wifi)?|_gaps|_measure(_160|_ble|_wifi)?|_rxafter(_wifi)?|_scan)?$"]='IEEE 802.15.4 timed TX and receive window self-test'
    ["(^|_)selftest_ieee802154_filter$"]='IEEE 802.15.4 receive filter self-test'
    ["(^|_)selftest_ieee802154_backoff$"]='IEEE 802.15.4 backoff self-test'
    ["(^|_)selftest_ieee802154_rng$"]='IEEE 802.15.4 entropy self-test'
    ["(^|_)bench_close$"]='IEEE 802.15.4 bench image'
    ["(^|_)bench_turnaround$"]='IEEE 802.15.4 bench image'
    ["(^|_)bench_ramp$"]='IEEE 802.15.4 bench image'
    ["(^|_)bench_cca_ed$"]='IEEE 802.15.4 bench image'
    ["(^|_)bench_watchdog$"]='IEEE 802.15.4 bench image'
    ["(^|_)bench_sfd_service_latency$"]='IEEE 802.15.4 bench image'
    ["(^|_)selftest_coex_wifi_ble$"]='Wi-Fi and BLE coexistence self-test'
    ["(^|_)selftest_coex_ble_peer$"]='BLE peer for the coexistence self-test'
    ["(^|_)bench_heap_fault_"]='radio heap exhaustion bench image'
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
# Both sides build in a cache that nothing else writes. Host tools such as regz and translate-c do
# not build byte for byte the same twice, the code they generate goes to a cache directory named
# after the tool's bytes, and the ELF's debug information records that directory. In a shared
# cache, a cache trim or another build that rebuilds a tool between the two sides changes every
# ESP image, which embeds the ELF's hash, while the stripped ELFs still match.
export ZIG_LOCAL_CACHE_DIR=$scratch/cache

build_suite() {
    local side=$1 suite=$2 prefix=$scratch/$1/$2 firmware=$scratch/$1/$2/firmware
    local file image stem pattern digest optional skip_reason

    cd -- "$checkout/examples/$suite"
    if ! "$zig" build -Doptimize=ReleaseSmall --prefix "$prefix"; then
        fail "$side failed to build $suite"
    fi

    for file in "$firmware"/**/*; do
        [[ -f "$file" ]] || continue
        image=$suite/${file#"$firmware"/}
        stem=${file##*/}
        stem=${stem%.*}
        optional=0
        skip_reason=
        if [[ "$suite" == nordic/nrf5x && "$stem" == xiao_nrf52840_sense_cc310_* ]]; then
            skip_reason='CC310 bench image'
        else
            for pattern in "${!excluded[@]}"; do
                if [[ "$stem" =~ $pattern ]]; then
                    optional=1
                    if [[ ${IMAGE_COMPARE_RADIO:-0} != 1 ]]; then
                        skip_reason=${excluded[$pattern]}
                    fi
                    break
                fi
            done
        fi
        # Excluding an image from the byte comparison still requires it on HEAD
        # if BASE built it. A new excluded image needs no BASE counterpart.
        if [[ -n "$skip_reason" ]]; then
            printf 'SKIP %s %q (%s)\n' "$side" "$image" "$skip_reason"
            printf '%q\t-\t1\n' "$image" >> "$scratch/$side.hashes"
            continue
        fi
        if [[ "$file" == *.elf ]]; then
            # An ELF is compared without its symbol table and debug sections: a new
            # declaration moves DWARF and symbols without changing what is flashed.
            # The flashed images (.uf2, .hex, .bin) are compared whole; ESP images
            # embed the ELF's hash, so a debug-only change still shows there.
            "$objcopy" --strip-all -- "$file" "$scratch/stripped.elf" ||
                fail "$side could not strip $image"
            digest=$(sha256sum < "$scratch/stripped.elf")
        elif [[ "$file" == *.bin && ${IMAGE_COMPARE_ESP_ELF_HASH:-} == ignore ]]; then
            # The ESP app image's embedded ELF hash, and the checksum and digest over it,
            # are cleared; every other byte, all flashed code and data, is compared.
            python3 -I "$repo/scripts/esp_image_strip_elf_hash.py" "$file" "$scratch/stripped.bin" ||
                fail "$side could not read $image as an ESP image"
            digest=$(sha256sum < "$scratch/stripped.bin")
        else
            digest=$(sha256sum < "$file")
        fi
        printf '%q\t%s\t%s\n' "$image" "${digest%% *}" "$optional" >> "$scratch/$side.hashes"
    done
}

build_commit() {
    local side=$1 commit=$2
    printf 'Building %s %s\n' "$side" "$commit"
    # Reuse the source path so that ELF files can embed the same debug paths.
    git -C "$repo" worktree add --quiet --detach "$checkout" "$commit"
    : > "$scratch/$side.hashes"
    build_suite "$side" nordic/nrf5x
    build_suite "$side" espressif/esp
    cd -- "$repo"
    git -C "$repo" worktree remove --force "$checkout"
}

build_commit BASE "$base"
build_commit HEAD "$head"

awk -F '\t' '
    FILENAME == ARGV[1] { base[$1] = $2; optional[$1] = $3; next }
    { head[$1] = $2; optional[$1] = $3 }
    END {
        for (image in base) {
            # An image BASE builds and HEAD does not is always a failure, radio images
            # included, so a deleted or renamed target cannot pass. Only a new radio
            # image (HEAD without a BASE counterpart) may be skipped, below.
            if (!(image in head)) {
                print "MISSING HEAD", image
                failed = 1
            } else if (base[image] != "-") {
                compared++
                if (base[image] != head[image]) {
                    print "DIFFER", image, base[image], head[image]
                    failed = 1
                } else {
                    print "MATCH", image, base[image]
                }
            }
        }
        for (image in head) {
            if (!(image in base)) {
                if (!optional[image]) {
                    print "MISSING BASE", image
                    failed = 1
                } else if (head[image] != "-") {
                    print "SKIP HEAD", image, "(no BASE counterpart)"
                }
            }
        }
        if (!compared) {
            print "image_compare: no images compared" > "/dev/stderr"
            failed = 1
        }
        if (failed) exit 1
    }
' "$scratch/BASE.hashes" "$scratch/HEAD.hashes" | sort -k2
