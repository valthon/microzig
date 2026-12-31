#!/usr/bin/env python3
"""The deepest stack a RISC-V image's function and everything it calls can use, from its listing.

Each function's frame is the sum of its `addi sp, sp, -N` adjustments, so a function that lowers
sp on more than one path counts all of them: an upper bound. Calls are followed through `jal`,
`jalr` and `j` relocations and through `auipc` + `jalr` pairs, whose target the script computes
when the listing names no function at it. ROM listings (`--rom`) give ROM functions their frames.
An indirect call (a register jump with no computed target) is followed only into the targets
`--indirect FUNCTION=TARGET[,TARGET...]` names for it, and `--indirect FUNCTION=` with no target
says FUNCTION's register jumps stay inside its own code (ROM memset's computed jumps into its
store sequence). A register jump is a return only when it is `jalr zero, 0(ra)` (`ret`, `jr ra`).
Any other indirect call, a call to an address no function starts at, a direct jump the listing
names no symbol for, a recursion or a write to sp other than an immediate adjustment has no bound
this script can give, and fails it.

    stack_depth.py <image.elf> <function>... [--rom rom.elf]... [--indirect f=t,...]...
                   [--exclude function]... [--switch function]... [--objdump llvm-objdump]

`--exclude` leaves a function out: a call to it counts no stack, and the output names every
excluded function the walk met (for a panic handler, which does not return to the path measured).
`--switch` names a cooperative context switch (`hal.rtos.sleep`): its loads of sp move to another
task's stack and come back to its own frame, so they count no stack of the task measured; name its
resume jump with `--indirect FUNCTION=`.

It prints, for each function, its depth in bytes and the deepest chain with each frame. Exit
status 0 when every function has a bound, 1 when one does not, 2 on a usage or tool error.
"""

import argparse
import re
import subprocess
import sys

MATTR = "+m,+a,+c,+zicsr,+zifencei"
FUNCTION = re.compile(r"^([0-9a-f]+) <(.+)>:$")
INSTRUCTION = re.compile(r"^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$")
TARGET = re.compile(r"<([^>]+)>\s*$")
LOWER = re.compile(r"^sp, sp, -(0x[0-9a-f]+|\d+)$")
RAISE = re.compile(r"^sp, sp, (0x[0-9a-f]+|\d+)$")
JALR_OFFSET = re.compile(r"^(-?(?:0x[0-9a-f]+|\d+))\((\w+)\)")
REGISTER = re.compile(r"^[a-z][a-z0-9]*$")
CALLS = ("jal", "jalr", "j", "jr", "tail", "call")
STORES = ("sb", "sh", "sw", "c.sw", "c.swsp")


def register_jump(mnemonic, operands):
    """(rd, rs1, offset) of a `jalr` or `jr` in any of llvm-objdump's spellings: `jalr rs1`,
    `jalr off(rs1)`, `jalr rd, off(rs1)`, `jalr rd, rs1, off`, `jr rs1`, `jr off(rs1)`; None when
    the operands are none of these."""
    parts = [p.strip() for p in TARGET.sub("", operands).split(",")]
    rd = "zero" if mnemonic == "jr" else "ra"
    if len(parts) == 2 and mnemonic == "jalr":
        rd, parts = parts[0], parts[1:]
    if len(parts) == 1:
        offset = JALR_OFFSET.match(parts[0])
        if offset:
            return rd, offset.group(2), int(offset.group(1), 0)
        if REGISTER.match(parts[0]):
            return rd, parts[0], 0
        return None
    if len(parts) == 3 and mnemonic == "jalr" and REGISTER.match(parts[1]):
        try:
            return parts[0], parts[1], int(parts[2], 0)
        except ValueError:
            return None
    return None


class Function:
    def __init__(self, name, address):
        self.name = name
        self.address = address
        self.frame = 0
        self.lowers = 0
        self.calls = set()
        self.call_addresses = []
        self.indirect = []
        self.unbounded = []
        self.sp_writes = []


def parse(listing, functions=None):
    """Functions by name, from one listing; `functions` adds to an earlier listing's."""
    functions = {} if functions is None else functions
    current = None
    auipc = None
    for line in listing.splitlines():
        match = FUNCTION.match(line)
        if match:
            name = match.group(2)
            current = functions.get(name) or Function(name, int(match.group(1), 16))
            functions[name] = current
            auipc = None
            continue
        if current is None:
            continue
        match = INSTRUCTION.match(line)
        if not match:
            continue
        address, mnemonic, operands = int(match.group(1), 16), match.group(2), match.group(3)
        # The auipc of an auipc + jalr pair is the instruction just before the jalr.
        previous, auipc = auipc, None
        if mnemonic == "auipc":
            register, _, immediate = operands.partition(",")
            auipc = (register.strip(), address + (int(immediate.strip(), 0) << 12))
            continue
        if mnemonic in ("addi", "c.addi16sp") and operands.startswith("sp, sp, "):
            lower = LOWER.match(operands)
            if lower:
                current.frame += int(lower.group(1), 0)
                current.lowers += 1
            elif not RAISE.match(operands):
                current.sp_writes.append(f"{address:x}: {mnemonic} {operands}")
            continue
        if operands.split(",")[0].strip() == "sp" and mnemonic not in CALLS + STORES:
            current.sp_writes.append(f"{address:x}: {mnemonic} {operands}")
            continue
        if mnemonic not in CALLS:
            continue
        if mnemonic in ("jalr", "jr"):
            jump = register_jump(mnemonic, operands)
            if jump and previous and jump[1] == previous[0]:
                current.call_addresses.append((address, (previous[1] + jump[2]) & 0xFFFFFFFF))
                continue
            if TARGET.search(operands) is None:
                if jump not in (("zero", "ra", 0), ("x0", "ra", 0)):
                    current.indirect.append(f"{address:x}: {mnemonic} {operands}")
                continue
        target = TARGET.search(operands)
        if target is None:
            current.unbounded.append(f"{address:x}: {mnemonic} {operands}, no symbol for its target")
            continue
        base, _, offset = target.group(1).partition("+")
        if base == current.name:
            continue  # a branch inside the function
        if offset or base.startswith(".L"):
            current.unbounded.append(f"{address:x}: {mnemonic} {operands}")
            continue
        current.calls.add(base)
    return functions


def resolve(functions):
    """Turns computed call addresses into function names; an address no function starts at is an
    unbounded call."""
    by_address = {f.address: f.name for f in functions.values()}
    for function in functions.values():
        for site, target in function.call_addresses:
            name = by_address.get(target)
            if name is None:
                function.unbounded.append(f"{site:x}: call to {target:#x}, no function starts there")
            elif name != function.name:
                function.calls.add(name)
        function.call_addresses = []


def depth(functions, indirect, name, path, problems, excluded=frozenset(), skipped=None, switches=frozenset()):
    """(bytes, chain) for `name` and its deepest callee chain, or None when it has no bound. A
    call to a function in `excluded` is not followed; `skipped` collects the ones met."""
    if name in excluded:
        if skipped is not None:
            skipped.add(name)
        return 0, []
    if name in path:
        problems.append(f"recursion: {' -> '.join(path + [name])}")
        return None
    function = functions.get(name)
    if function is None:
        problems.append(f"no listing for {name} (called from {path[-1] if path else 'the command line'})")
        return None
    callees = set(function.calls)
    if function.indirect:
        if name in indirect:
            callees |= set(indirect[name])
        else:
            problems.extend(f"indirect call in {name}: {site}" for site in function.indirect)
    switch = name in switches
    if not switch:
        problems.extend(f"sp write in {name}: {site}" for site in function.sp_writes)
    problems.extend(f"call with no function in {name}: {site}" for site in function.unbounded)
    deepest = (0, [])
    bounded = ((switch or not function.sp_writes) and not function.unbounded
               and (not function.indirect or name in indirect))
    for callee in sorted(callees):
        below = depth(functions, indirect, callee, path + [name], problems, excluded, skipped, switches)
        if below is None:
            bounded = False
        elif below[0] > deepest[0]:
            deepest = below
    if not bounded:
        return None
    return function.frame + deepest[0], [(name, function.frame, function.lowers)] + deepest[1]


def listing(objdump, elf):
    return subprocess.run([objdump, "-d", "--no-show-raw-insn", f"--mattr={MATTR}", elf],
                          check=True, capture_output=True, text=True).stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("elf")
    parser.add_argument("functions", nargs="+")
    parser.add_argument("--rom", action="append", default=[])
    parser.add_argument("--indirect", action="append", default=[])
    parser.add_argument("--exclude", action="append", default=[])
    parser.add_argument("--switch", action="append", default=[])
    parser.add_argument("--objdump", default="llvm-objdump")
    args = parser.parse_args()
    indirect = {}
    for entry in args.indirect:
        source, equals, targets = entry.partition("=")
        if not source or not equals:
            parser.error(f"--indirect {entry}: expected FUNCTION=[TARGET,...]")
        indirect.setdefault(source, []).extend(t for t in targets.split(",") if t)
    try:
        functions = parse(listing(args.objdump, args.elf))
        for rom in args.rom:
            parse(listing(args.objdump, rom), functions)
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"stack_depth: {error}", file=sys.stderr)
        return 2
    resolve(functions)
    failed = False
    for name in args.functions:
        problems = []
        skipped = set()
        result = depth(functions, indirect, name, [], problems, frozenset(args.exclude), skipped,
                       frozenset(args.switch))
        for problem in sorted(set(problems)):
            print(f"FAIL {problem}")
        if result is None:
            print(f"{name}: no bound")
            failed = True
            continue
        chain = " -> ".join(f"{n} {frame}" + (f" ({lowers} adjustments)" if lowers > 1 else "")
                            for n, frame, lowers in result[1])
        print(f"{name}: {result[0]} bytes")
        print(f"  {chain}")
        if skipped:
            print(f"  not followed: {', '.join(sorted(skipped))}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
