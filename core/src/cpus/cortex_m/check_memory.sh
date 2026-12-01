#!/usr/bin/env bash
# Run the host tests and verify the ReleaseSmall LLVM output for the C exports.
set -euo pipefail

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$source_dir/../../../.." && pwd)
zig=${ZIG:-zig}
mkdir -p -- "$repo/.zig-cache"
scratch=$(mktemp -d "$repo/.zig-cache/cortex-m-memory.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

"$zig" test "$source_dir/memory.zig" -OReleaseSmall -fllvm
cat > "$scratch/exports.zig" <<'ZIG'
comptime {
    @import("memory").export_symbols();
}
ZIG

for cpu in cortex_m0 cortex_m0plus cortex_m3 cortex_m33 cortex_m4 cortex_m55 cortex_m7; do
    "$zig" build-obj -target thumb-freestanding-eabi -mcpu="$cpu" -OReleaseSmall -fllvm \
        --dep memory -Mroot="$scratch/exports.zig" -Mmemory="$source_dir/memory.zig" \
        -femit-bin="$scratch/memory.o"

    # LLVM can outline shared instruction sequences in this standalone object.
    # Check those bodies too so an outlined library call cannot pass the check.
    llvm-nm --defined-only --format=posix "$scratch/memory.o" |
        awk '$1 ~ /^OUTLINED_FUNCTION_[0-9]+$/ { print $1 }' > "$scratch/outlined"
    mapfile -t outlined < "$scratch/outlined"
    for symbol in memcpy memset memmove "${outlined[@]}"; do
        llvm-objdump --no-show-raw-insn --reloc --disassemble-symbols="$symbol" \
            "$scratch/memory.o" > "$scratch/disassembly"
        # Allow local branches and calls to the audited outlines. Any other
        # call or tail call, including a call to the current symbol, fails.
        if ! awk -v symbol="$symbol" '
            $2 == "<" symbol ">:" { found = 1 }
            /R_ARM_/ { bad = 1 }
            $2 ~ /^bl(x)?(\.[nw])?$/ {
                if (symbol ~ /^OUTLINED_FUNCTION_/ || $0 !~ /<OUTLINED_FUNCTION_[0-9]+>/) bad = 1
                next
            }
            $2 ~ /^(b(eq|ne|hs|cs|lo|cc|mi|pl|vs|vc|hi|ls|ge|lt|gt|le|al|x)?|cbnz|cbz)(\.[nw])?$/ {
                if ($2 == "bx" && $3 == "lr") next
                if (!match($0, "<" symbol "\\+")) bad = 1
            }
            END { exit (!found || bad) }
        ' "$scratch/disassembly"; then
            printf '%s: %s has an unexpected branch or relocation\n' "$cpu" "$symbol" >&2
            cat "$scratch/disassembly" >&2
            exit 1
        fi
    done
done
