#!/usr/bin/env python3
"""Checks `hal.ecc`'s engine scrub against an image's listing.

`hal.ecc.multiply_blinded` overwrites `engine_scrub_bytes` of stack below the frame it runs in
(`scrub_engine_stack`), where the engine calls' frames held operand words. This script reads the
disassembly of one RISC-V image and checks that:

- `hal.ecc.scrub_engine_stack` is one leaf function whose frame is exactly `--scrub-bytes`;
- every function that calls it reaches at least one engine call (a `hal.ecc.*` function), and
  the deepest stack an engine call and everything it calls reaches below that function's frame
  is no deeper than the scrub's frame.

An engine call is reached directly, or through `p256-ct`'s `blinded.*` functions: when the
compiler does not inline `Blinded(Engine).run` into `multiply_blinded`, the engine calls are made
from `run`'s frame, below the caller's, after `run` has called `blinded.scrub_stack`, so that
scrub never covers them. Such a chain counts every frame on its way: the `blinded.*` functions
and any function between them and the engine call. Paths from a `blinded.*` callee that reach no
engine call are not counted; `p256-ct` scrubs those frames itself (`blinded.scrub_stack`, gate
G1). An indirect call on such a path is not followed: `Blinded`'s only function pointer is the
caller's `Rng.fill` (blinded.zig, `Rng`), and the engine is a comptime type whose calls are direct.

A callee closure of an engine call that makes an indirect call, calls an address with no symbol,
or recurses has no depth this script can bound, and fails the check; so does a call with no
symbol, a recursion or a function with no listing on a path from a `blinded.*` callee.

    check_engine_scrub.py <image.elf> [--objdump llvm-objdump] [--scrub-bytes 512]

Exit status 0 when every check holds, 1 when one fails, 2 on a usage or tool error.
"""

import argparse
import re
import subprocess
import sys

SCRUB = "hal.ecc.scrub_engine_stack"
ENGINE_PREFIX = "hal.ecc."
BLINDED_PREFIX = "blinded."
MATTR = "+m,+a,+c,+zicsr,+zifencei"

FUNCTION = re.compile(r"^([0-9a-f]+) <(.+)>:$")
INSTRUCTION = re.compile(r"^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$")
TARGET = re.compile(r"<([^>]+)>\s*$")
FRAME = re.compile(r"^sp, sp, -(0x[0-9a-f]+|\d+)$")


class Function:
    def __init__(self, name):
        self.name = name
        self.frame = 0
        self.calls = set()
        self.indirect = []
        self.unresolved = []


def parse(listing):
    functions = {}
    current = None
    for line in listing.splitlines():
        match = FUNCTION.match(line)
        if match:
            current = functions.setdefault(match.group(2), Function(match.group(2)))
            continue
        if current is None:
            continue
        match = INSTRUCTION.match(line)
        if not match:
            continue
        mnemonic, operands = match.group(2), match.group(3)
        if mnemonic == "addi" and current.frame == 0:
            frame = FRAME.match(operands)
            if frame:
                current.frame = int(frame.group(1), 0)
        if mnemonic not in ("jal", "jalr", "j", "jr", "tail", "call"):
            continue
        target = TARGET.search(operands)
        if target is None:
            # `jr ra` is a return; any other register jump with no symbol is an indirect call.
            if mnemonic in ("jalr", "jr") and operands.split(",")[0].strip() not in ("ra", "0(ra)"):
                current.indirect.append(f"{match.group(1)}: {mnemonic} {operands}")
            continue
        name = target.group(1)
        base, _, offset = name.partition("+")
        if base == current.name:
            continue  # a branch inside the function
        if offset or base.startswith(".L"):
            current.unresolved.append(f"{match.group(1)}: {mnemonic} {operands}")
            continue
        current.calls.add(base)
    return functions


def depth(functions, name, path, problems):
    """Bytes of stack `name` and its deepest callee chain use, or None when it cannot be bounded."""
    if name in path:
        problems.append(f"recursion: {' -> '.join(path + [name])}")
        return None
    function = functions.get(name)
    if function is None:
        problems.append(f"no listing for {name} (called from {path[-1]})")
        return None
    for site in function.indirect:
        problems.append(f"indirect call in {name}: {site}")
    for site in function.unresolved:
        problems.append(f"call with no symbol in {name}: {site}")
    deepest = 0
    for callee in sorted(function.calls):
        below = depth(functions, callee, path + [name], problems)
        if below is None:
            return None
        deepest = max(deepest, below)
    if function.indirect or function.unresolved:
        return None
    return function.frame + deepest


def engine_chains(functions, name, path, problems):
    """(bytes, chain) for every engine call reached from `name` without passing one, each the
    frames from `name` down to the engine call plus that call's own depth, or None when a path
    cannot be followed. `name` is not an engine function."""
    if name in path:
        problems.append(f"recursion: {' -> '.join(path + [name])}")
        return None
    function = functions.get(name)
    if function is None:
        problems.append(f"no listing for {name} (called from {path[-1]})")
        return None
    for site in function.unresolved:
        problems.append(f"call with no symbol in {name}: {site}")
    if function.unresolved:
        return None
    chains = []
    for callee in sorted(function.calls):
        if callee == SCRUB:
            continue
        if callee.startswith(ENGINE_PREFIX):
            below = depth(functions, callee, path + [name], problems)
            if below is None:
                return None
            chains.append((function.frame + below, [name, callee]))
            continue
        below = engine_chains(functions, callee, path + [name], problems)
        if below is None:
            return None
        chains.extend((function.frame + size, [name] + chain) for size, chain in below)
    return chains


def caller_chains(functions, caller, problems):
    """(bytes, chain) for every engine call `caller` reaches, directly or through `blinded.*`."""
    chains = []
    for callee in sorted(functions[caller].calls):
        if callee == SCRUB:
            continue
        if callee.startswith(ENGINE_PREFIX):
            below = depth(functions, callee, [caller], problems)
            if below is not None:
                chains.append((below, [callee]))
        elif callee.startswith(BLINDED_PREFIX):
            below = engine_chains(functions, callee, [caller], problems)
            if below is not None:
                chains.extend(below)
    return chains


def check(functions, scrub_bytes):
    failures = []
    scrub = functions.get(SCRUB)
    if scrub is None:
        return [f"{SCRUB} is not in the image"], []
    if scrub.frame != scrub_bytes:
        failures.append(f"{SCRUB} frame is {scrub.frame} bytes, not {scrub_bytes}")
    if scrub.calls or scrub.indirect or scrub.unresolved:
        failures.append(f"{SCRUB} is not a leaf: {sorted(scrub.calls) + scrub.indirect + scrub.unresolved}")
    callers = sorted(f.name for f in functions.values() if SCRUB in f.calls)
    if not callers:
        failures.append(f"nothing calls {SCRUB}")
    lines = []
    for caller in callers:
        problems = []
        chains = caller_chains(functions, caller, problems)
        failures.extend(f"{caller}: {p}" for p in problems)
        deepest, via = max(chains, default=(0, None))
        via_text = " -> ".join(via) if via else None
        lines.append(f"caller {caller} frame={functions[caller].frame} engine_chains={len(chains)} "
                     f"deepest_bytes={deepest} via={via_text}")
        if not chains:
            failures.append(f"{caller}: calls {SCRUB} but reaches no engine call ({ENGINE_PREFIX}*)")
        if deepest > scrub_bytes:
            failures.append(f"{caller}: the engine chain {via_text} reaches {deepest} bytes, past the scrub's {scrub_bytes}")
    return failures, lines


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("elf")
    parser.add_argument("--objdump", default="llvm-objdump")
    parser.add_argument("--scrub-bytes", type=int, default=512)
    args = parser.parse_args()
    try:
        listing = subprocess.run([args.objdump, "-d", "--no-show-raw-insn", f"--mattr={MATTR}", args.elf],
                                 check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"check_engine_scrub: {error}", file=sys.stderr)
        return 2
    failures, lines = check(parse(listing), args.scrub_bytes)
    for line in lines:
        print(line)
    for failure in failures:
        print(f"FAIL {failure}")
    print(f"check_engine_scrub {args.elf}: {'FAIL' if failures else 'PASS'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
