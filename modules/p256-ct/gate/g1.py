#!/usr/bin/env python3
"""Gate G1 (docs/design/esp-ecc-blinding.md, Evidence): the object code of p256-ct's core, built
the way images build it, from a root made of the core's callers.

Usage:
  g1.py --zig ZIG --out DIR --module SRC --module-root SRC/ROOT.zig --target {rv32,m4,m33}
        --root ROOT.zig [--module-option NAME=VALUE ...] [--dep NAME=FILE ...]
        [--entries a,b,...] [--callers fn=entry,...] [--scrub NAME]
        [--controls GATE_CONTROLS_DIR] [--cache-dir DIR] [--global-cache-dir DIR] [--objdump TOOL]

Each design row builds an object with -ffunction-sections from ROOT at the image's optimize mode
(ReleaseSmall, ReleaseFast, ReleaseSafe), with the modules given by --dep at the same mode (the
callers' own source) and p256-ct (its declared root inside SRC, its src directory) as its own
module at ReleaseFast. ROOT and every --dep module import p256-ct as `p256_ct`; ROOT also
imports each --dep module by name.
analyze.py gates the core's functions (src/ct.zig: every function in a section `.text.ct.` or
`.text..Lct.`, whatever its symbol is called, or with a symbol prefixed `ct.`) and checks that each entry point
exists and is called, not inlined, by the callers listed.

With --controls, the positive controls of the design run too; each must fail for its named
reason, or the check is broken and the gate fails:
  inlinable    the entry points as plain `pub fn`: inlined_core or missing_entries
  same-mode    the core at the image's mode: on Thumb ReleaseSmall, indirect_jumps or foreign_refs
               (literal-pool calls, outlined code); elsewhere printed for information
  finished-mask  the barriers on the finished masks only: it_blocks on Thumb
  indirect     a call through a function-pointer table added to the core: indirect_jumps
  add-pc, mov-pc, ldr-pc  on Thumb, a jump written as `add pc, r0`, `mov pc, r0` and
               `ldr pc, [r0]` in a core function: indirect_jumps
  extern       a core function calling a symbol the object does not define: foreign_refs
  address-ref  the inlinable listings with every relocation from outside the core to a core
               internal rewritten as an address relocation, as a literal-pool word loaded and
               called through a register would be: inlined_core
  peer-address  g1_peer_check and the core's sections of the ReleaseSmall inlinable listing,
               judged against scalar_check alone, with g1_peer_check's calls to core internals
               removed on Thumb (its literal-pool address words stay) and rewritten as address
               relocations on RV32: inlined_core
  add-sp       a core function moving sp by a register (Thumb `add.w sp, sp, r12`, RV32
               `add sp, sp, t0`): unparsed
  sp-copy      a core function lowering sp through a register copy (Thumb `sub.w r12, sp, r12;
               mov sp, r12`, RV32 `sub t0, sp, t0; mv sp, t0`): unparsed
  addi-sp      on RV32, a core function setting sp from another register (`addi sp, t0, 16`):
               unparsed
  ret-reg      a core function returning through lr or ra loaded from data (Thumb `ldr r1, [r0];
               mov lr, r1; bx lr`, RV32 `lw t0, 0(a0); mv ra, t0; ret`): indirect_jumps
  ret-slot     a core function returning through its saved return-address slot after a store of
               data over it (Thumb `push {r7, lr}; ldr r1, [r0]; str r1, [sp, #4]; pop {r7, pc}`,
               RV32 `sw ra, 12(sp)`, then `sw t0, 12(sp)` with t0 loaded from a0, then
               `lw ra, 12(sp); ret`): indirect_jumps
  scrub-chain  the driver's draw, outside the core, moving sp by a register: unparsed
  split-header the design listing with a function header inserted inside a core function, as
               an objdump printing a symbol G1 does not know would: unparsed
  switch       a switch on a data byte added to the core: indexed_memory or pointer_as_data
  stack-index  a stack array indexed by a data byte: indexed_memory
  frame-pointer  the design with p256-ct built with frame pointers: on RV32 scrub_short (the
               frame pointer's slot below the scrub's saved registers is not written); on Thumb
               printed for information
  scrub-short  the driver's scrub cut to 256 bytes: scrub_short
  scrub-partial  the scrub's buffer kept at full size, its loop writing only the first 256 bytes:
               scrub_short
  scrub-hole   the scrub's loop skipping one word near the top of its buffer: scrub_short
  exported     a function of ct.zig exported under its own name (`control_exported`, no `ct.`
               prefix on its symbol in ReleaseSmall images) with a loop on data:
               conditional_branches
  promoted     plain Zig, a pointer argument the optimizer promotes to the limb it points at, the
               borrow of that limb minus 5 indexing a volatile stack table (on Thumb through the
               carry flag of a `subs` of the argument register): pointer_as_data or
               indexed_memory
  dirty-arg    a core function passing a pointer formed from a data bit (an element of a stack
               table) to another core function: indexed_memory
  dirty-tail   the same through a tail call, into a global table: indexed_memory
  movs-flags   on Thumb, `movs r1, r0` of the argument register, the flags it sets read by
               `mrs apsr` (where the target has DSP) and used as an index: pointer_as_data
  std-*        std's P-256 Scalar and Fe on RV32: conditional_branches
  borrow       plain Zig in the core, the borrow of a 64-bit subtraction indexing a two-entry
               volatile stack table (on Thumb the borrow reaches the index through the carry
               flag): indexed_memory
  tail-call    a core function loading lr or ra from data and tail-calling another core
               function (Thumb `b.w`, RV32 `tail`): indirect_jumps
  store-above  a store of data at or above the entry sp, then a return through the saved slot:
               indirect_jumps
  misaligned   a word store of data at sp + 2 (Thumb) or sp + 10 (RV32), overlapping the saved
               return-address slot, then a return through it: indirect_jumps
  straddle     a halfword store of data at sp + 3 (Thumb) or sp + 11 (RV32), crossing into the
               saved return-address slot, then a return through it: indirect_jumps
  store-unplaced  a store the pass cannot place (Thumb `str r1, [r0, r2]`, RV32 through a
               constant address), then a return through the saved slot: indirect_jumps
  rdhi-lr, rdhi-index  on Thumb, a long multiply-accumulate (smlalbb where the target has DSP,
               umlal on Cortex-M33) writing data into its second destination, used as lr for a
               return (indirect_jumps) or as an index (indexed_memory)
  vmov-lr      on Thumb, `vmov r2, lr, s0, s1` then `bx lr`: indirect_jumps
  msr          on Thumb, `mov.w r12, #2; msr control, r12`: unparsed, by the `msr` alone
  mrs          on Thumb, `mrs r0, control` on its own: unparsed

p256-ct is built from the root and with the options its build.zig declares the module with for
images, which add_g1 reads from that declaration and passes as --module-root and
--module-option: `omit_frame_pointer = true`, so without frame pointers. Before any row the gate
fails when the declaration leaves omit_frame_pointer out (the module then inherits the image's
setting, which G1 cannot see), sets an option G1 has no flag for (MODULE_OPTION_FLAGS), or has
its root outside SRC. Its positive controls (options-undeclared-fp, options-unmapped-option,
options-outside-root) must fail that check. In the asm controls, no frame pointer also keeps a
compiler frame from wrapping the asm, whose own return then fails for the control's rule and not
on sp alone.

Before the rows, the source check (`source_check`), because analyze.py's scope is compiler
output: every file below the module's source directory, subdirectories included, is Zig source;
it imports only std, builtin and Zig files inside that directory; it has no @cImport, no
linksection and no `section` or `linksection` field, spelled `.section`, `.@"section"` (escapes
decoded; one it cannot decode is refused) or as @field's name (an @field whose name is not one
string literal is refused); it holds asm only in the named mask barrier, as the exact statement
BARRIER_ASM (template and constraints, whitespace aside; top-level comptime asm included); and
the package's build.zig adds no assembly, C, object or library input to it. Its positive controls
must fail it: the source with an extra asm block, the barrier's template set to `nop`, the
barrier with an extra `"{sp}"` input, the module copies the asm controls above are built from,
asm in a file in a subdirectory, top-level comptime asm, an import of a file outside the package,
a C import, an assembly file beside the source, a linksection, an export to a named section
spelled `.section`, `.@"section"`, `.@"sec\\x74ion"` and through @field, and a build.zig adding an
assembly file and a C source.

The listing tool is llvm-objdump: $LLVM_OBJDUMP (or --objdump) when set, otherwise the first of
llvm-objdump, llvm-objdump-21 and llvm-objdump-18 on PATH whose LLVM major version is one the
parsing is tested against (TESTED_LLVM). The gate prints the tool and version it used; a missing
or untested tool fails it.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODES = ('ReleaseSmall', 'ReleaseFast', 'ReleaseSafe')
TARGETS = {
    # port/espressif/esp/build.zig esp_rv32imac_target
    'rv32': (['-target', 'riscv32-freestanding-eabi',
              '-mcpu=generic_rv32+m+a+c+zicsr+zifencei'], 'riscv32'),
    # port/nordic/nrf5x/build.zig nrf52_target
    'm4': (['-target', 'thumb-freestanding-eabihf', '-mcpu=cortex_m4+vfp4d16sp'], 'thumb'),
    # port/silabs/efr32/build.zig, EFR32MG24
    'm33': (['-target', 'thumb-freestanding-eabihf', '-mcpu=cortex_m33+fp_armv8d16sp'], 'thumb'),
}
# The features the listing tool decodes, those of the build: without them llvm-objdump prints
# the Cortex-M33 target's VFP instructions as `<unknown>`.
OBJDUMP_FLAGS = {'rv32': [], 'm4': ['--mattr=+vfp4d16sp'], 'm33': ['--mattr=+fp-armv8d16sp']}
ENTRIES = 'blind_prepare,on_curve,scalar_check,equal32,copy_if_one'
# p256-ct's module options (build.zig, passed by add_g1 as --module-option NAME=VALUE) and the
# flag each value builds with. A declared option not in this table fails the gate: G1 would build
# something other than the declared module. `omit_frame_pointer` must be declared: left out, the
# module inherits the image's setting (a root built without the flag keeps frame pointers).
MODULE_OPTION_FLAGS = {
    'omit_frame_pointer': {'true': '-fomit-frame-pointer', 'false': '-fno-omit-frame-pointer'},
}
REQUIRED_MODULE_OPTIONS = ('omit_frame_pointer',)
# LLVM major versions whose llvm-objdump output analyze.py's parsing has been run against, with
# every control failing for its reason. CI installs llvm-18 (.github/workflows/ci.yml).
TESTED_LLVM = (18, 21)
INSTALL_HINT = ('install a tested LLVM (Debian/Ubuntu: sudo apt-get install llvm-18) and, if its '
                'tool is not on PATH as llvm-objdump-18, set LLVM_OBJDUMP to its path')


# Bytes the scrub covers beyond the deepest chain under its caller: an interrupt taken at the
# chain's deepest point pushes its entry frame, the interrupted registers, below it before the
# handler moves to its own stack. 128 is the ESP scheduler's preemption entry, the larger of the
# two RV32 entries (docs/design/esp-ecc-blinding.md, BLE SMP adapter). The Thumb targets are
# checked with the same figure; their exception frame is not measured here.
TRAP_MARGIN = 128


def parse():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--zig', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--module', required=True, help="p256-ct's src directory")
    ap.add_argument('--module-root', required=True, help="the module's declared root source file")
    ap.add_argument('--module-option', action='append', default=[], metavar='NAME=VALUE',
                    help='an option the module is declared with')
    ap.add_argument('--target', required=True, choices=sorted(TARGETS))
    ap.add_argument('--root', required=True)
    ap.add_argument('--dep', action='append', default=[], metavar='NAME=FILE')
    ap.add_argument('--entries', default=ENTRIES)
    ap.add_argument('--callers', default='')
    ap.add_argument('--scrub')
    ap.add_argument('--controls')
    ap.add_argument('--cache-dir')
    ap.add_argument('--global-cache-dir')
    ap.add_argument('--objdump', default=os.environ.get('LLVM_OBJDUMP'))
    return ap.parse_args()


def llvm_major(tool):
    """(major, version string) of an llvm-objdump, or None when it does not say."""
    r = subprocess.run([tool, '--version'], capture_output=True, text=True)
    m = re.search(r'LLVM version (\d+)\.(\d+)\.(\d+)', r.stdout)
    return (int(m.group(1)), m.group(0)) if r.returncode == 0 and m else None


def find_objdump(explicit):
    """The listing tool and its version; exits 2, saying how to fix it, when there is none."""
    names = [explicit] if explicit else \
        ['llvm-objdump'] + [f'llvm-objdump-{v}' for v in sorted(TESTED_LLVM, reverse=True)]
    seen = []
    for name in names:
        path = shutil.which(name)
        if path is None:
            continue
        ver = llvm_major(path)
        if ver is not None and ver[0] in TESTED_LLVM:
            return path, ver[1]
        seen.append(f'{path} ({ver[1] if ver else "no LLVM version in --version"})')
    tested = ', '.join(str(v) for v in TESTED_LLVM)
    if seen:
        print(f'G1: {"; ".join(seen)}: not an LLVM version the gate is tested with ({tested}); '
              f'{INSTALL_HINT}')
    else:
        print(f'G1: {" or ".join(names)} not found; {INSTALL_HINT}')
    sys.exit(2)


args = parse()
out = Path(args.out).resolve()
out.mkdir(parents=True, exist_ok=True)
objdump, objdump_version = find_objdump(args.objdump)
print(f'G1 {args.target}: listings by {objdump}, {objdump_version}')
tflags, arch = TARGETS[args.target]
deps = [d.split('=', 1) for d in args.dep]
failures = []


# The source check: hand-written asm and foreign code in the module are out of the object
# analyzer's scope (analyze.py reads compiler output), so the module's source directory holds
# only Zig files, imports only std, builtin and its own files, holds asm only in the named mask
# barrier, with an empty template, which emits no instruction, and the package's build.zig adds
# no assembly, C or object file.
BARRIERS = {'ct.zig': ('barrier',)}
ASM_RE = re.compile(r'(?<![\w@.])asm(?!\w)')
IMPORT_RE = re.compile(r'@import\s*\(')
IMPORT_ARG_RE = re.compile(r'@import\s*\(\s*"([^"\\]*)"\s*\)')
NAMED_IMPORTS = ('std', 'builtin')
FORBIDDEN = (
    (re.compile(r'@cImport(?!\w)'), 'a C import'),
    # Code placed in a section of its own would not be in the sections G1 gates the core by.
    (re.compile(r'(?<![\w@.])linksection(?!\w)'), 'linksection'),
    (re.compile(r'\.\s*(?:section|linksection)(?!\w)'), 'an export to a named section'),
)
# The other spellings of a field name: a quoted identifier (`.@"section"`) and @field's name.
# Their names are string literals, which zig_code blanks, so they are read from the text; a name
# this check cannot read (an escape it does not decode, an operand that is not one literal) is
# refused like the field itself.
SECTION_FIELDS = ('section', 'linksection')
QUOTED_RE = re.compile(r'\.\s*@"')
QUOTED_ARG_RE = re.compile(r'\.\s*@("(?:[^"\\\n]|\\.)*")')
FIELD_RE = re.compile(r'@field\s*\(')
# The mask barrier's asm statement, exactly: whitespace outside string literals is not compared.
BARRIER_ASM = 'asm volatile ("" : [y] "+r" (y), );'
BUILD_FORBIDDEN = re.compile(
    r'\b(addAssemblyFile|addCSourceFiles?|addCSource|addObjectFile|addObject|linkLibrary|'
    r'linkSystemLibrary|addIncludePath|addSystemIncludePath|addLibraryPath|addCMacro)\b')


def zig_code(text, strings=True):
    """`text` with comments and (unless `strings` is false) string and character literals blanked
    (offsets and newlines kept), so that a search for a keyword sees only code."""
    out, i, n = list(text), 0, len(text)

    def blank(a, b):
        for k in range(a, b):
            if out[k] != '\n':
                out[k] = ' '

    while i < n:
        if text.startswith('//', i) or text.startswith('\\\\', i):
            j = text.find('\n', i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
        elif text[i] in '"\'':
            q, j = text[i], i + 1
            while j < n and text[j] not in (q, '\n'):
                j += 2 if text[j] == '\\' else 1
            if strings:
                blank(i + 1, min(j, n))
            i = j + 1
        else:
            i += 1
    return ''.join(out)


def zig_string(lit):
    """The value of one Zig string literal `lit` (quotes included), or None when it is not one
    or holds an escape this decodes not."""
    if len(lit) < 2 or lit[0] != '"' or lit[-1] != '"':
        return None
    out, i, body = [], 0, lit[1:-1]
    simple = {'n': '\n', 'r': '\r', 't': '\t', '\\': '\\', "'": "'", '"': '"'}
    while i < len(body):
        c = body[i]
        if c == '"' or c == '\n':
            return None
        if c != '\\':
            out.append(c)
            i += 1
            continue
        e = body[i + 1:i + 2]
        if e in simple:
            out.append(simple[e])
            i += 2
        elif e == 'x' and re.fullmatch(r'[0-9a-fA-F]{2}', body[i + 2:i + 4]):
            out.append(chr(int(body[i + 2:i + 4], 16)))
            i += 4
        elif e == 'u' and (u := re.match(r'\{([0-9a-fA-F]{1,6})\}', body[i + 2:])):
            out.append(chr(int(u.group(1), 16)))
            i += 2 + u.end()
        else:
            return None
    return ''.join(out)


def close_paren(code, open_at):
    """The offset of the `)` closing the `(` at `open_at` in `code`, or len(code)."""
    depth = 0
    for k in range(open_at, len(code)):
        depth += {'(': 1, ')': -1}.get(code[k], 0)
        if depth == 0:
            return k
    return len(code)


def canonical(code):
    """`code`, without comments, with whitespace outside string literals dropped except one
    space between two words: the form two spellings of one statement share."""
    out, k, n = [], 0, len(code)
    while k < n:
        c = code[k]
        if c == '"':
            j = k + 1
            while j < n and code[j] not in '"\n':
                j += 2 if code[j] == '\\' else 1
            out.append(code[k:j + 1])
            k = j + 1
        elif c.isspace():
            while k < n and code[k].isspace():
                k += 1
            if out and re.match(r'\w', out[-1][-1]) and k < n and re.match(r'\w', code[k]):
                out.append(' ')
        else:
            out.append(c)
            k += 1
    return ''.join(out)


def asm_statement(text, code, at):
    """The asm statement at `at` (through its `;`), comments dropped, in canonical form."""
    open_at = code.find('(', at)
    end = close_paren(code, open_at) if open_at >= 0 else len(code) - 1
    semi = re.match(r'\s*;', code[end + 1:])
    stop = end + 1 + (semi.end() if semi else 0)
    return canonical(zig_code(text, strings=False)[at:stop])


def source_check(src, build_file=None):
    """Problems with the module's source directory `src`, every file below it included: a file
    that is not Zig source, an import of anything but std, builtin or a Zig file of the module, a
    C import, a named section (a linksection, or a `section` field in any spelling), asm outside
    the named barrier functions, and a barrier whose body is not exactly one asm, the statement
    BARRIER_ASM; and, given the package's `build_file`, an assembly, C or object input it adds."""
    src = Path(src).resolve()
    problems = []
    for p in sorted(src.rglob('*')):
        if p.is_dir():
            continue
        rel = p.relative_to(src).as_posix()
        if p.suffix != '.zig':
            problems.append(f'{rel}: not Zig source (the module holds only .zig files)')
            continue
        text = p.read_text()
        code = zig_code(text)

        def line(at):
            return code.count('\n', 0, at) + 1

        for m in IMPORT_RE.finditer(code):
            a = IMPORT_ARG_RE.match(text, m.start())
            name = a.group(1) if a else None
            if name in NAMED_IMPORTS:
                continue
            target = (p.parent / name).resolve() if name and name.endswith('.zig') else None
            if target is None or not target.is_relative_to(src) or not target.is_file():
                problems.append(f'{rel}:{line(m.start())}: @import of {name or "an unread operand"}, '
                                f'not std, builtin or a Zig file of the module')
        for rx, what in FORBIDDEN:
            for m in rx.finditer(code):
                problems.append(f'{rel}:{line(m.start())}: {what}')
        for m in QUOTED_RE.finditer(code):
            a = QUOTED_ARG_RE.match(text, m.start())
            name = zig_string(a.group(1)) if a else None
            if name is None or name in SECTION_FIELDS:
                problems.append(f'{rel}:{line(m.start())}: an export to a named section '
                                f'(the field {name or "an unread quoted identifier"})')
        for m in FIELD_RE.finditer(code):
            close = close_paren(code, m.end() - 1)
            parts = code[m.end():close].split(',')
            # @field(operand, name): the name is the second operand, one string literal.
            name = zig_string(text[m.end() + len(parts[0]) + 1:close].strip()) \
                if len(parts) == 2 else None
            if name is None or name in SECTION_FIELDS:
                problems.append(f'{rel}:{line(m.start())}: an export to a named section '
                                f'(@field of {name or "an unread name"})')
        spans = []
        for fn in BARRIERS.get(rel, ()):
            heads = list(re.finditer(r'\bfn\s+' + fn + r'\s*\(', code))
            if len(heads) != 1:
                problems.append(f'{rel}: {len(heads)} definitions of the barrier {fn}')
                continue
            start = code.find('{', heads[0].end())
            depth, end = 0, len(code)
            for k in range(start, len(code)):
                depth += {'{': 1, '}': -1}.get(code[k], 0)
                if depth == 0:
                    end = k
                    break
            spans.append((fn, start, end))
            if len(ASM_RE.findall(code[start:end])) != 1:
                problems.append(f'{rel}: the barrier {fn} does not hold exactly one asm')
        for m in ASM_RE.finditer(code):
            if not any(a < m.start() < b for _, a, b in spans):
                problems.append(f'{rel}:{line(m.start())}: asm outside the mask barrier '
                                f'({", ".join(BARRIERS.get(rel, ())) or "none in this file"})')
            elif asm_statement(text, code, m.start()) != canonical(BARRIER_ASM):
                problems.append(f'{rel}:{line(m.start())}: the barrier\'s asm is not exactly '
                                f'`{BARRIER_ASM}` (an empty template, emitting no instruction, '
                                f'and the one register operand)')
    if build_file is not None:
        build_file = Path(build_file)
        if not build_file.is_file():
            problems.append(f'{build_file}: no build.zig beside the module')
        else:
            code = zig_code(build_file.read_text())
            for m in BUILD_FORBIDDEN.finditer(code):
                problems.append(f'{build_file.name}:{code.count(chr(10), 0, m.start()) + 1}: '
                                f'{m.group(1)}, an input G1 does not see')
    return problems


# A core function's section, with -ffunction-sections: `.text.`, an optional LLVM hotness prefix,
# an optional `.L`, then the qualified name, which starts with `ct.` for every function of ct.zig
# whatever its symbol is called (analyze.py's is_core reads the same).
CORE_SECTION_RE = re.compile(r'^\.text\.(?:(?:unlikely|hot|startup|exit|split)\.)?(?:\.L)?ct\.')


def core_symbols(lines):
    """The function symbols a listing defines in core sections."""
    syms, sec = set(), None
    for l in lines:
        m = re.match(r'^Disassembly of section (.+):$', l)
        if m:
            sec = m.group(1)
            continue
        h = re.match(r'^[0-9a-f]+ <(.+)>:$', l)
        if h and sec and CORE_SECTION_RE.match(sec) and not re.match(r'^\.L(tmp)?\d*\s*$',
                                                                     h.group(1)):
            syms.add(h.group(1).removeprefix('.L'))
    return syms


def judge_source(head, src, expect_fail, build_file=None):
    problems = source_check(src, build_file)
    failed = bool(problems)
    ok = failed == expect_fail
    print(f'{head}: {"fail" if failed else "pass"} (expected {"fail:source" if expect_fail else "pass"}) '
          f'{"ok" if ok else "UNEXPECTED"}')
    for p in problems:
        print('  ' + p)
    if not ok:
        failures.append(head)


def module_flags(root, src, options):
    """The flags the module is built with from its declared `options` (NAME=VALUE), and the
    problems: an option G1 has no flag for, a required one left out, a root outside `src`."""
    flags, problems, seen = [], [], set()
    for o in options:
        name, _, value = o.partition('=')
        seen.add(name)
        flag = MODULE_OPTION_FLAGS.get(name, {}).get(value)
        if flag is None:
            problems.append(f'the module is declared with {name}={value}, which G1 has no flag for')
        else:
            flags.append(flag)
    for name in REQUIRED_MODULE_OPTIONS:
        if name not in seen:
            problems.append(f'the module does not declare {name}: it inherits the image\'s')
    if not Path(root).resolve().is_relative_to(Path(src).resolve()):
        problems.append(f'the module\'s root {root} is outside its source directory {src}')
    return flags, problems


def mutated(name, edits=(), append=None, root_append=None):
    """A copy of the module's src directory with textual edits; each edit must apply."""
    dst = out / f'mod_{name}'
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(args.module, dst)
    for file, old, new, count in edits:
        p = dst / file
        text = p.read_text()
        found = text.count(old)
        if found != count:
            print(f'G1: control {name}: expected {count} of {old!r} in {file}, found {found}')
            sys.exit(2)
        p.write_text(text.replace(old, new))
    if append:
        p = dst / 'ct.zig'
        p.write_text(p.read_text() + '\n' + Path(append).read_text())
    if root_append:
        p = dst / module_rel
        p.write_text(p.read_text() + '\n' + root_append)
    return dst / module_rel


def build(label, image, prim, root, module, dep_list, flags=None):
    base = out / f'{label}_{args.target}_{image}_{prim}'
    cmd = [args.zig, 'build-obj', *tflags, '-ffunction-sections', f'-femit-bin={base}.o']
    if args.cache_dir:
        cmd += ['--cache-dir', args.cache_dir]
    if args.global_cache_dir:
        cmd += ['--global-cache-dir', args.global_cache_dir]
    # Root first: its mode, its imports.
    cmd += ['-O', image, '-fno-stack-check', '--dep', 'p256_ct']
    for name, _ in dep_list:
        cmd += ['--dep', name]
    cmd += [f'-Mroot={root}']
    for name, path in dep_list:
        cmd += ['-O', image, '-fno-stack-check', '--dep', 'p256_ct', f'-M{name}={path}']
    cmd += ['-O', prim, '-fno-stack-check', *(primitive_flags if flags is None else flags),
            f'-Mp256_ct={module}']
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        return None, r.stdout + r.stderr
    dis = subprocess.run([objdump, '-d', '-r', '--no-show-raw-insn',
                          *OBJDUMP_FLAGS[args.target], f'{base}.o'],
                         capture_output=True, text=True)
    if dis.returncode != 0:
        return None, dis.stderr
    Path(f'{base}.dis').write_text(dis.stdout)
    return Path(f'{base}.dis'), ''


def row(label, expect, image, prim, root, module, analyze_args, dep_list=(), flags=None):
    """expect: 'pass', 'info' or 'fail:<reason>|<reason>...' (any one of them must be reported).
    Returns the listing, or None when the build failed."""
    listing, err = build(label, image, prim, root, module, list(dep_list), flags)
    head = f'{label} {args.target} image={image} primitive={prim}'
    if listing is None:
        print(f'{head}: BUILD FAILED')
        print(err)
        failures.append(head)
        return None
    judge(head, listing, expect, analyze_args)
    return listing


def judge(head, listing, expect, analyze_args):
    env = dict(os.environ, NO_COLOR='1')
    r = subprocess.run([sys.executable, '-B', str(HERE / 'analyze.py'), str(listing), arch,
                        *analyze_args], capture_output=True, text=True, env=env)
    verdict = 'pass' if r.returncode == 0 else 'fail'
    if r.returncode not in (0, 1):
        print(f'{head}: ANALYZER ERROR\n{r.stdout}{r.stderr}')
        failures.append(head)
        return
    m = re.search(r'^  reasons: (.*)$', r.stdout, re.M)
    reasons = set(m.group(1).split(',')) if m else set()
    if expect == 'pass':
        ok = verdict == 'pass'
    elif expect == 'info':
        ok = True
    else:
        ok = verdict == 'fail' and bool(reasons & set(expect[5:].split('|')))
    mark = 'info' if expect == 'info' else ('ok' if ok else 'UNEXPECTED')
    print(f'{head}: {verdict} (expected {expect}) {mark}')
    for line in r.stdout.rstrip('\n').split('\n'):
        print('  ' + line)
    if not ok:
        failures.append(head)


core = ['--core', 'ct.']
design_args = [*core, '--entries', args.entries]
if args.callers:
    design_args += ['--callers', args.callers]
if args.scrub:
    design_args += ['--scrub', args.scrub, '--scrub-margin', str(TRAP_MARGIN)]
module = Path(args.module_root)
primitive_flags, option_problems = module_flags(module, args.module, args.module_option)
print(f'G1 {args.target}: p256-ct root {module}, '
      f'module flags {" ".join(primitive_flags) or "none"}')
if option_problems:
    for p in option_problems:
        print('  ' + p)
    print(f'G1 {args.target}: FAIL: the module options G1 builds with')
    sys.exit(1)
module_rel = module.resolve().relative_to(Path(args.module).resolve())

judge_source(f'source {args.target}', args.module, False, Path(args.module).parent / 'build.zig')
design_listing = {}
for mode in MODES:
    design_listing[mode] = row('design', 'pass', mode, 'ReleaseFast', args.root, module,
                               design_args, deps)

if args.controls:
    controls = Path(args.controls)
    # The module-option check's positive controls: the declaration without omit_frame_pointer,
    # with an option G1 has no flag for, and with a root outside the source directory.
    declared = args.module_option
    no_fp = [o for o in declared if not o.startswith('omit_frame_pointer=')]
    for label, opts, root in (('undeclared-fp', no_fp, module),
                              ('unmapped-option', [*declared, 'red_zone=false'], module),
                              ('outside-root', declared, Path(args.module).parent / 'build.zig')):
        problems = module_flags(root, args.module, opts)[1]
        ok = bool(problems)
        print(f'options-{label} {args.target}: {"fail" if ok else "pass"} (expected fail:options) '
              f'{"ok" if ok else "UNEXPECTED"}')
        for p in problems:
            print('  ' + p)
        if not ok:
            failures.append(f'options-{label} {args.target}')
    # The design listing with a function header inserted inside the first core function, as
    # an objdump that prints a symbol G1 does not know would: unparsed.
    src = design_listing['ReleaseFast']
    if src is not None:
        lines = src.read_text().split('\n')
        core_syms = core_symbols(lines)
        at = next((i for i, l in enumerate(lines)
                   if (h := re.match(r'^0+ <(.+)>:$', l)) and h.group(1).removeprefix('.L')
                   in core_syms), None)
        if at is None:
            print(f'G1: control split-header: no core function in {src}')
            sys.exit(2)
        lines.insert(at + 4, '00000004 <g1_inserted>:')
        doctored = out / f'split-header_{args.target}.dis'
        doctored.write_text('\n'.join(lines))
        judge(f'split-header {args.target} (design ReleaseFast listing, doctored)', doctored,
              'fail:unparsed', design_args)
    thumb = arch == 'thumb'
    inlinable = mutated('inlinable', [('ct.zig', 'pub noinline fn ', 'pub fn ', 5)])
    finished = mutated('finished_mask', [
        ('ct.zig', 'return barrier(0 -% (barrier(bit) & 1));', 'return barrier(0 -% (bit & 1));', 1),
        ('ct.zig', '    const v = barrier(x);\n', '    const v = x;\n', 1),
        ('ct.zig', 'mask_of(barrier(borrow) & ~barrier(carry))', 'mask_of(borrow & ~carry)', 1),
    ])
    scrub_small = mutated('scrub_small', [
        ('blinded.zig', 'pub const scrub_bytes = 1536;', 'pub const scrub_bytes = 256;', 1)])
    # The scrub's frame kept, the region it writes cut: to 256 bytes, and by one word near the
    # top of its buffer.
    scrub_partial = mutated('scrub_partial', [
        ('blinded.zig', 'for (0..scrub_bytes) |i| v[i] = 0;', 'for (0..256) |i| v[i] = 0;', 1)])
    scrub_hole = mutated('scrub_hole', [
        ('blinded.zig', 'for (0..scrub_bytes) |i| v[i] = 0;',
         'for (0..scrub_bytes) |i| {\n        if (i < scrub_bytes - 8 or i >= scrub_bytes - 4) v[i] = 0;\n    }', 1)])
    exported = mutated('exported', append=controls / 'exported.zig',
                       root_append='pub const g1_controls = @import("ct.zig");\n')
    tail = mutated('tail', append=controls / 'tail.zig',
                   root_append='pub const g1_controls = @import("ct.zig");\n')
    # A register-sized sp move in the driver's draw, on the scrub's chain but outside the core.
    sp_move = '"sub.w sp, sp, r12"' if thumb else '"sub sp, sp, zero"'
    scrub_chain = mutated('scrub_chain', [
        ('blinded.zig', 'error{RngFailed}!void {\n    var attempt: u32 = 0;\n',
         'error{RngFailed}!void {\n    asm volatile (' + sp_move + ');\n'
         '    var attempt: u32 = 0;\n', 1)])
    # The source check's positive controls: an asm block added to the core, the barrier's
    # template made non-empty, and the analyzer's asm controls (in the core, and in the driver).
    source_asm = mutated('source_asm', root_append=None)
    p = source_asm.parent / 'ct.zig'
    p.write_text(p.read_text() + '\nfn g1_source_control() void {\n    asm volatile ("nop");\n}\n')
    source_template = mutated('source_template', [
        ('ct.zig', '    asm volatile (""\n', '    asm volatile ("nop"\n', 1)])
    for label, copy in (('extra-asm', source_asm), ('barrier-template', source_template),
                        ('tail-controls', tail), ('scrub-chain', scrub_chain)):
        judge_source(f'source-{label} {args.target}', copy.parent, True)
    # Other ways into the module's source: asm in a file below src/, a top-level comptime asm,
    # an import of a file outside the package, a C import, an assembly or C file beside the
    # source, and an assembly or C file added by the package's build.zig.
    subdir = mutated('source_subdir', [
        ('ct.zig', 'const limbs = 8;\n', 'const g1_hint = @import("arch/hint.zig");\nconst limbs = 8;\n', 1)])
    (subdir.parent / 'arch').mkdir()
    (subdir.parent / 'arch' / 'hint.zig').write_text('pub inline fn hint() void {\n    asm volatile ("nop");\n}\n')
    top_asm = mutated('source_top_asm', [
        ('ct.zig', 'const limbs = 8;\n', 'comptime {\n    asm (".globl g1_top");\n}\nconst limbs = 8;\n', 1)])
    outside = mutated('source_outside', [
        ('ct.zig', 'const limbs = 8;\n', 'const g1_outside = @import("../outside.zig");\nconst limbs = 8;\n', 1)])
    (outside.parent.parent / 'outside.zig').write_text('pub fn f() void {}\n')
    cimport = mutated('source_cimport', [
        ('ct.zig', 'const limbs = 8;\n', 'const g1_c = @cImport(@cInclude("g1.h"));\nconst limbs = 8;\n', 1)])
    asm_file = mutated('source_asm_file')
    (asm_file.parent / 'g1.S').write_text('.globl g1_s\ng1_s:\n    nop\n')
    section = mutated('source_section', [
        ('ct.zig', 'pub noinline fn equal32(', 'pub noinline fn equal32_placed() linksection(".g1") void {}\n\npub noinline fn equal32(', 1)])
    # An export to a named section, spelled as a field name, a quoted identifier (with an escape
    # too) and through @field; and the barrier's asm with an extra input constraint.
    placed = 'fn g1_placed() callconv(.c) void {}\n\npub noinline fn equal32('
    exports = []
    for label, spelling in (('export-section', '.section = ".g1"'),
                            ('export-quoted', '.@"section" = ".g1"'),
                            ('export-escaped', '.@"sec\\x74ion" = ".g1"')):
        exports.append((label, mutated(f'source_{label}', [
            ('ct.zig', 'pub noinline fn equal32(', placed + 'comptime {\n    @export(&g1_placed, '
             '.{ .name = "g1_placed", ' + spelling + ' });\n}\n\n' + 'pub noinline fn equal32(',
             1)])))
    exports.append(('export-field', mutated('source_export_field', [
        ('ct.zig', 'pub noinline fn equal32(',
         placed + 'comptime {\n    var o: std.lang.ExportOptions = .{ .name = "g1_placed" };\n'
         '    @field(o, "section") = ".g1";\n    @export(&g1_placed, o);\n}\n\n'
         'pub noinline fn equal32(', 1)])))
    exports.append(('barrier-constraint', mutated('source_barrier_constraint', [
        ('ct.zig', '        : [y] "+r" (y),\n    );',
         '        : [y] "+r" (y),\n        : [s] "{sp}" (x),\n    );', 1)])))
    for label, copy in (('subdir-asm', subdir), ('top-asm', top_asm), ('outside-import', outside),
                        ('cimport', cimport), ('asm-file', asm_file), ('linksection', section),
                        *exports):
        judge_source(f'source-{label} {args.target}', copy.parent, True)
    for label, call in (('build-asm', 'addAssemblyFile'), ('build-csource', 'addCSourceFile')):
        pkg = out / f'pkg_{label}'
        if pkg.exists():
            shutil.rmtree(pkg)
        shutil.copytree(args.module, pkg / 'src')
        build_zig = (Path(args.module).parent / 'build.zig').read_text()
        hook = '    const test_step = b.step('
        if build_zig.count(hook) != 1:
            print(f'G1: control {label}: expected one {hook!r} in build.zig')
            sys.exit(2)
        (pkg / 'build.zig').write_text(build_zig.replace(
            hook, f'    b.modules.get("p256_ct").?.{call}(b.path("src/g1.S"));\n' + hook))
        judge_source(f'source-{label} {args.target}', pkg / 'src', True, pkg / 'build.zig')
    inlinable_listing = {}
    for mode in MODES:
        inlinable_listing[mode] = row('inlinable', 'fail:inlined_core|missing_entries', mode,
                                      'ReleaseFast', args.root, inlinable, design_args, deps)
    # The inlinable listings with every relocation from a function outside the core to a core
    # internal rewritten as an address (a literal-pool word loaded and called through a register
    # would be one): inlined_core.
    addr_reloc = 'R_ARM_ABS32' if thumb else 'R_RISCV_32'
    entry_names = set(args.entries.split(','))
    for mode, src in inlinable_listing.items():
        if src is None:
            continue
        lines, fn, rewritten = [], None, 0
        text = src.read_text().split('\n')
        core_syms = core_symbols(text)
        for l in text:
            m = re.match(r'^[0-9a-f]+ <(.+)>:$', l)
            # An assembler-local label inside a function (LLVM 18 on RV32) is not a function.
            if m and not re.match(r'^\.L(tmp)?\d*\s*$', m.group(1)):
                fn = m.group(1).removeprefix('.L')
            r = re.match(r'^(\s+[0-9a-f]+:\s+)(R_[A-Z0-9_]+)(\s+)(\S+)$', l)
            if r and fn and fn not in core_syms:
                target = re.sub(r'(\+|-)0x[0-9a-f]+$', '', r.group(4)).removeprefix('.L')
                if target in core_syms and target.split('.')[-1] not in entry_names:
                    l = r.group(1) + addr_reloc + r.group(3) + r.group(4)
                    rewritten += 1
            lines.append(l)
        if rewritten == 0:
            print(f'G1: control address-ref: no call to a core internal in {src}')
            sys.exit(2)
        doctored = out / f'address-ref_{args.target}_{mode}.dis'
        doctored.write_text('\n'.join(lines))
        judge(f'address-ref {args.target} image={mode} (inlinable listing, {rewritten} '
              f'relocations rewritten as {addr_reloc})', doctored, 'fail:inlined_core',
              design_args)
    # g1_peer_check and the core's sections of the ReleaseSmall inlinable listing, where
    # scalar_check stays a function, judged against that one entry, so that only the address
    # reference can fail it. g1_peer_check's call relocations to core internals are removed on
    # Thumb, leaving the literal-pool words the compiler emitted, and rewritten as addresses on
    # RV32, which emits none: inlined_core.
    src = inlinable_listing['ReleaseSmall']
    if src is not None:
        calls = {'R_ARM_THM_CALL', 'R_ARM_THM_JUMP24', 'R_RISCV_CALL_PLT', 'R_RISCV_CALL'}
        lines, keep, fn, addresses = [], False, None, 0
        text = src.read_text().split('\n')
        core_syms = core_symbols(text)
        for l in text:
            m = re.match(r'^Disassembly of section (.+):$', l)
            if m:
                keep = m.group(1).endswith('.g1_peer_check') or \
                    CORE_SECTION_RE.match(m.group(1)) is not None
                if keep:
                    lines.append(l)
                continue
            if not keep:
                continue
            h = re.match(r'^[0-9a-f]+ <(.+)>:$', l)
            if h and not re.match(r'^\.L(tmp)?\d*\s*$', h.group(1)):
                fn = h.group(1)
            r = re.match(r'^(\s+[0-9a-f]+:\s+)(R_[A-Z0-9_]+)(\s+)(\S+)$', l)
            if r and fn == 'g1_peer_check':
                target = re.sub(r'(\+|-)0x[0-9a-f]+$', '', r.group(4)).removeprefix('.L')
                if target in core_syms and target.split('.')[-1] not in entry_names:
                    if r.group(2) in calls:
                        if thumb:
                            continue
                        l = r.group(1) + addr_reloc + r.group(3) + r.group(4)
                    addresses += 1
            lines.append(l)
        if addresses == 0:
            print(f'G1: control peer-address: no address of a core internal left in {src}')
            sys.exit(2)
        doctored = out / f'peer-address_{args.target}.dis'
        doctored.write_text('\n'.join(lines))
        judge(f'peer-address {args.target} image=ReleaseSmall (g1_peer_check and the core, '
              f'{addresses} address references to core internals)', doctored, 'fail:inlined_core',
              [*core, '--entries', 'scalar_check', '--callers', 'g1_peer_check=scalar_check'])
    for mode in MODES:
        expect = 'fail:indirect_jumps|foreign_refs' if thumb and mode == 'ReleaseSmall' else 'info'
        row('same-mode', expect, mode, mode, args.root, module, design_args, deps)
    if thumb:
        for mode in MODES:
            row('finished-mask', 'fail:it_blocks', mode, 'ReleaseFast', args.root, finished,
                design_args, deps)
    if args.scrub:
        # The design with frame pointers kept: on RV32 the scrub leaves the frame pointer's slot
        # unwritten (scrub_short), which is why the module declares them omitted.
        for mode in MODES:
            row('frame-pointer', 'info' if thumb else 'fail:scrub_short', mode, 'ReleaseFast',
                args.root, module, design_args, deps,
                module_flags(module, args.module, [*no_fp, 'omit_frame_pointer=false'])[0])
        for mode in MODES:
            row('scrub-short', 'fail:scrub_short', mode, 'ReleaseFast', args.root, scrub_small,
                design_args, deps)
        for mode in MODES:
            row('scrub-chain', 'fail:unparsed', mode, 'ReleaseFast', args.root, scrub_chain,
                design_args, deps)
        for label, copy in (('scrub-partial', scrub_partial), ('scrub-hole', scrub_hole)):
            for mode in MODES:
                row(label, 'fail:scrub_short', mode, 'ReleaseFast', args.root, copy, design_args,
                    deps)
    # A function of the core exported under its own name, beside a design-like caller of
    # scalar_check: conditional_branches.
    exported_root = out / 'root_exported.zig'
    exported_root.write_text('const controls = @import("p256_ct").g1_controls;\n\n'
                             'export fn g1_control(x: *const [32]u8) u32 {\n'
                             '    return controls.scalar_check(x);\n}\n')
    for mode in MODES:
        row('exported', 'fail:conditional_branches', mode, 'ReleaseFast', exported_root, exported,
            [*core, '--entries', 'scalar_check', '--callers', 'g1_control=scalar_check'])
    tail_rows = [
        ('borrow', 'control_borrow', 'fail:indexed_memory',
         'controls.control_borrow(x, out);\n    return 0;'),
        ('tail-call', 'control_tail', 'fail:indirect_jumps', 'return controls.control_tail(x);'),
        ('store-above', 'control_store_above', 'fail:indirect_jumps',
         'return controls.control_store_above(x);'),
        ('misaligned', 'control_misaligned', 'fail:indirect_jumps',
         'return controls.control_misaligned(x);'),
        ('straddle', 'control_straddle', 'fail:indirect_jumps',
         'return controls.control_straddle(x);'),
        ('store-unplaced', 'control_store_unplaced', 'fail:indirect_jumps',
         'return controls.control_store_unplaced(x);'),
        ('indirect', 'control_indirect', 'fail:indirect_jumps',
         'return controls.control_indirect(x);'),
        ('switch', 'control_switch', 'fail:indexed_memory|pointer_as_data',
         'return controls.control_switch(x);'),
        ('stack-index', 'control_stack', 'fail:indexed_memory',
         'controls.control_stack(x, out);\n    return 0;'),
        ('extern', 'control_extern', 'fail:foreign_refs', 'return controls.control_extern(x);'),
        ('add-sp', 'control_add_sp', 'fail:unparsed', 'return controls.control_add_sp(x);'),
        ('sp-copy', 'control_sp_copy', 'fail:unparsed', 'return controls.control_sp_copy(x);'),
        ('ret-reg', 'control_ret_reg', 'fail:indirect_jumps',
         'return controls.control_ret_reg(x);'),
        ('ret-slot', 'control_ret_slot', 'fail:indirect_jumps',
         'return controls.control_ret_slot(x);'),
        ('promoted', 'control_promoted', 'fail:pointer_as_data|indexed_memory',
         'return controls.control_promoted(x);'),
        ('dirty-arg', 'control_dirty_arg', 'fail:indexed_memory',
         'controls.control_dirty_arg(x, out);\n    return 0;'),
        ('dirty-tail', 'control_dirty_tail', 'fail:indexed_memory',
         'return controls.control_dirty_tail(x);'),
    ]
    if not thumb:
        tail_rows.append(('addi-sp', 'control_addi_sp', 'fail:unparsed',
                          'return controls.control_addi_sp(x);'))
    if thumb:
        tail_rows += [
            (f'{form}-pc', f'control_{form}_pc', 'fail:indirect_jumps',
             f'return controls.control_{form}_pc(x);') for form in ('add', 'mov', 'ldr')]
        tail_rows += [
            ('rdhi-lr', 'control_rdhi_lr', 'fail:indirect_jumps',
             'return controls.control_rdhi_lr(x);'),
            ('rdhi-index', 'control_rdhi_index', 'fail:indexed_memory',
             'return controls.control_rdhi_index(x);'),
            ('vmov-lr', 'control_vmov_lr', 'fail:indirect_jumps',
             'return controls.control_vmov_lr(x);'),
            ('msr', 'control_msr', 'fail:unparsed', 'return controls.control_msr(x);'),
            ('mrs', 'control_mrs', 'fail:unparsed', 'return controls.control_mrs(x);'),
            ('movs-flags', 'control_movs_flags', 'fail:pointer_as_data',
             'return controls.control_movs_flags(x);'),
        ]
    for label, entry, expect, body in tail_rows:
        root = out / f'root_{label}.zig'
        root.write_text('const controls = @import("p256_ct").g1_controls;\n\n'
                        'export fn g1_control(x: *const [32]u8, out: *[32]u8) u32 {\n'
                        f'    _ = &out;\n    {body}\n}}\n')
        for mode in MODES:
            row(label, expect, mode, 'ReleaseFast', root, tail,
                [*core, '--entries', entry, '--callers', f'g1_control={entry}'])
    if arch == 'riscv32':
        for name in ('std_fe', 'std_scalar'):
            for mode in MODES:
                row(name.replace('_', '-'), 'fail:conditional_branches', mode, mode,
                    controls / 'std_root.zig', controls / f'{name}.zig', [])

print(f'G1 {args.target}: ' + ('FAIL: ' + '; '.join(failures) if failures else 'pass'))
sys.exit(1 if failures else 0)
