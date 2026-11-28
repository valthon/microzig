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

# Use Zig's syntax tree so comments and line breaks cannot change the
# inventory. Require a literal array and a literal name in every entry.
cat > "$scratch/selectors.zig" <<'ZIG'
const std = @import("std");
const Ast = std.zig.Ast;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    const path = args[1];
    const source = try std.Io.Dir.cwd().readFileAllocOptions(
        init.io,
        path,
        allocator,
        .limited(1024 * 1024),
        .of(u8),
        0,
    );
    const tree = try Ast.parse(allocator, source, .{ .mode = .zig });
    if (tree.errors.len != 0) std.process.fatal("cannot parse {s}", .{path});

    const body = for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, decl).?;
        const name = tree.tokenSlice(proto.name_token orelse continue);
        if (std.mem.eql(u8, name, "build")) break tree.nodeData(decl).node_and_node[1];
    } else std.process.fatal("{s} has no build function", .{path});
    var body_buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&body_buffer, body).?;

    var out = std.Io.File.stdout().writer(init.io, &.{});
    for (args[2..]) |table| {
        var node = for (statements) |statement| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const name = tree.tokenSlice(decl.ast.mut_token + 1);
            if (std.mem.eql(u8, name, table)) break decl.ast.init_node.unwrap() orelse
                std.process.fatal("{s}: {s} has no initializer", .{ path, table });
        } else std.process.fatal("{s}: missing example table {s}", .{ path, table });
        if (tree.nodeTag(node) == .address_of) node = tree.nodeData(node).node;
        var array_buffer: [2]Ast.Node.Index = undefined;
        const array = tree.fullArrayInit(&array_buffer, node) orelse {
            // The parser treats an empty .{} as a struct literal.
            if (tree.fullStructInit(&array_buffer, node)) |empty| {
                if (empty.ast.fields.len == 0) continue;
            }
            std.process.fatal("{s}: {s} must be an array literal", .{ path, table });
        };
        for (array.ast.elements, 1..) |entry, index| {
            const name = try selector(tree, allocator, entry) orelse
                std.process.fatal("{s}: cannot classify {s} entry {d}", .{ path, table, index });
            try out.interface.print("{s}\n", .{name});
        }
    }
}

fn selector(tree: Ast, allocator: std.mem.Allocator, entry: Ast.Node.Index) !?[]const u8 {
    var buffer: [2]Ast.Node.Index = undefined;
    const fields = tree.fullStructInit(&buffer, entry) orelse return null;
    for (fields.ast.fields) |value| {
        // A struct field value is preceded by its identifier and equals sign.
        const token = tree.firstToken(value) - 2;
        const field = tree.tokenSlice(token);
        const key = if (std.mem.startsWith(u8, field, "@\""))
            try std.zig.string_literal.parseAlloc(allocator, field[1..])
        else
            field;
        if (!std.mem.eql(u8, key, "name")) continue;
        if (tree.nodeTag(value) != .string_literal) return null;
        const name = try std.zig.string_literal.parseAlloc(allocator, tree.tokenSlice(tree.nodeMainToken(value)));
        if (name.len == 0) return null;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return null;
        }
        return name;
    }
    return null;
}
ZIG

build_suite() {
    local side=$1 suite=$2 prefix=$scratch/install
    local selectors name radio_name file image stem digest found
    local -a tables formats
    local -A hashes=()

    cd -- "$checkout/examples/$suite"
    if [[ "$suite" == nordic/nrf5x ]]; then
        tables=(available_examples)
    else
        tables=(examples board_examples)
    fi
    selectors=$("$zig" run "$scratch/selectors.zig" -- "$PWD/build.zig" "${tables[@]}" | sort -u) ||
        fail "$side could not enumerate examples for $suite"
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
            if [[ "$suite" == nordic/nrf5x && "$stem" == "$name" ]] ||
                [[ "$suite" == espressif/esp && "$stem" =~ ^(esp32_c[36](_direct_boot|_flashless)?|xiao_esp32_c6)_${name}$ ]]; then
                found=true
                break
            fi
        done
        "$found" || fail "$side built no image for $suite/$name"

        # Substring matches and ESP's unconditional LP builds can produce the
        # same image in multiple invocations. Require each copy to agree.
        for file in "$prefix"/firmware/*; do
            # Leave out the debug ELF when a board-format image exists.
            formats=("${file%.*}".*)
            if [[ "$file" == *.elf ]] && (( ${#formats[@]} > 1 )); then
                continue
            fi
            image=${file##*/}
            digest=$(sha256sum < "$file")
            digest=${digest%% *}
            if [[ "${hashes[$image]:-$digest}" != "$digest" ]]; then
                fail "$side produced inconsistent builds of $suite/$image"
            fi
            hashes[$image]=$digest
        done
        rm -rf -- "$prefix"
    done

    (( ${#hashes[@]} > 0 )) || fail "$side installed no images for $suite"
    for image in "${!hashes[@]}"; do
        printf '%s/%s %s\n' "$suite" "$image" "${hashes[$image]}"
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
