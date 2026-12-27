# p256-ct

Constant-time P-256 arithmetic for secret values, and the two-call blinded scalar multiplication
over an accelerator. The design is
[docs/design/esp-ecc-blinding.md](../../docs/design/esp-ecc-blinding.md) (Constant-time primitive,
Shared code).

## Entry points

| Function | Returns all ones when |
| --- | --- |
| `blind_prepare(k, r, s)` | 1 ≤ k < n, 2 ≤ r < n, r ≠ k and neither 16-byte half of r is zero; writes s = k·r⁻¹ mod n |
| `scalar_check(k)` | 1 ≤ k < n |
| `on_curve(x, y, z)` | x, y, z are each below p and z = 0 or the point satisfies the curve equation in Jacobian coordinates |
| `equal32(a, b)` | the two 32-byte strings are equal |

Every value is big-endian bytes, and every answer is a `u32` mask: all ones or zero. A caller
branches only on a whole mask, and only where the verdict may be public.

`Blinded(Engine).run(engine, k, point, rng, out)` checks k, draws r, prepares s, scrubs the stack
below its frame (on every return once the core has run, a failed draw included) and runs `r·P`
then `s·(r·P)` on an engine with `begin`, `multiply`, `read` and `end`. It is not a mask function:
it branches on the core's whole verdicts and returns an error union.

## Use

Import the module from this package at ReleaseFast, whatever the image's optimize mode:

```zig
const p256_ct = b.dependency("p256_ct", .{ .target = target, .optimize = .fast }).module("p256_ct");
module.addImport("p256_ct", p256_ct);
```

The package's `build.zig` declares the module without frame pointers. The constant-time claim is
Gate G1's, and G1 checks that build: `add_g1` reads the module's root and options from that
declaration and passes them to the gate, which builds the module with them, and fails when the
declaration leaves `omit_frame_pointer` out (the module would inherit the image's setting) or sets
an option it has no flag for.

## Gate G1

`gate/g1.py` builds an object from a root of the core's callers (here `gate/callers.zig`) at each
image mode (ReleaseSmall, ReleaseFast, ReleaseSafe) with p256-ct at ReleaseFast, for the ESP
RV32IMAC, nRF52 Cortex-M4 and EFR32MG24 Cortex-M33 targets, disassembles it with
`llvm-objdump -d -r` and fails, in the core (every function in a section of `src/ct.zig`,
whatever its symbol is called), on a conditional branch, an IT block, an indirect jump (a return
or tail call that does not provably go to the entry return address included), an indexed load or
store (an index derived from the condition flags included), a call passing a pointer derived from
data, a pointer argument read as data (a flag-setting copy included), or a call out of the core;
and on a core function inlined into a caller, a write to the stack pointer it cannot size, or a
scrub that writes less of the stack, without a gap, than the deepest call chain below its caller
needs. It reads instructions through an allowlist, one table per ISA: any mnemonic or operand
form not in it fails the gate as unparsed. Its scope is compiler output: a source check fails the
gate when any file below `src/` is not Zig, imports anything but std, builtin and the module's
own files, uses `@cImport`, `linksection` or a `section` field (also as a quoted identifier or
through `@field`), or holds asm other than the mask barrier's exact statement,
or when `build.zig` adds an assembly, C or object input. The positive controls are builds that
break one rule each; every one must fail.

`zig build test` runs the host tests in every optimize mode and G1 over this package's callers,
with the controls. A package with its own callers adds the gate with `add_g1` from this
package's `build.zig`. G1 needs `python3` and an `llvm-objdump` from a major LLVM version its
parsing is tested against (`TESTED_LLVM` in `gate/g1.py`: 18 and 21). `LLVM_OBJDUMP` names the
tool; otherwise G1 takes the first tested one of `llvm-objdump`, `llvm-objdump-21` and
`llvm-objdump-18` on `PATH` (Debian/Ubuntu: `sudo apt-get install llvm-18`), and prints the tool
and version it used. Any other version fails the gate.
