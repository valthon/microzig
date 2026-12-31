#!/usr/bin/env python3
"""Gate G1's checks on one `llvm-objdump -d -r --no-show-raw-insn` listing of an object built with
-ffunction-sections (every function in its own section, every call a relocation).
docs/design/esp-ecc-blinding.md, Evidence, says what each check is for and what it assumes.

Usage: analyze.py <listing> <riscv32|thumb> [--core PREFIX] [--entries a,b,...]
                  [--callers fn=entry,...] [--scrub NAME]

Without --core every function is gated (the std controls). With --core, the gated functions are
the core's: those whose section, after `.text.`, an optional LLVM hotness prefix and an optional
`.L`, starts with PREFIX (the core's file), or whose symbol, after a leading `.L`, does. The
section carries the function's qualified name whatever its symbol is called, so a core function
exported under a name of its own is gated. The called-not-inlined rules apply to the rest of the
object.

Threat model: the listing is compiler output. G1 is there to catch the compiler introducing a
secret-dependent branch, table, jump or call into the core; hand-written asm in the core is
banned at the source level (g1.py's source check), except the named mask barrier, whose empty
template emits no instruction. The rules below that rest on compiler ABI are named as such.

Instructions are read through an allowlist, one table per ISA (RV32IMAC; Thumb-2 for Cortex-M4
and Cortex-M33, VFP included): for each mnemonic and operand form, every register it reads and
writes, implicit ones included; its memory accesses and how their addresses are formed; and its
effect on sp and pc. The condition flags are registers (N, Z, C, V, Q, GE and the FPSCR flags):
flag-setting instructions write them, and adc, sbc, rrx, sel, mrs apsr, the conditional forms
and IT blocks read them. A d register is the pair of s registers it aliases. A mnemonic, or an
operand form, that the table does not have is `unparsed` in a gated function and in every
function on the scrub's chain; there is no generic fallback. That includes msr to anything but
the APSR flags, mrs of anything but the APSR, and any write to sp outside the counted forms.

Counts, each of which fails the listing when nonzero:
  conditional_branches  RISC-V b<cond> and compressed forms; Thumb b<cond>(.w/.n), cbz, cbnz
  it_blocks             Thumb it/itt/ite/... (predicated execution)
  indirect_jumps        a jump or call through a register that is not a return or a relocated
                        call: RISC-V jr/jalr other than `ret`/`jr ra` and other than the jalr or
                        jr of a relocated auipc pair; Thumb blx and bx to a register (bx lr
                        excepted), tbb/tbh, data processing that writes pc, a load into pc other
                        than a pop. A return (RISC-V ret, jr ra; Thumb bx lr, mov pc, lr, pop and
                        ldm sp! with pc, ldr pc, [sp], #4) and a tail call (a jump relocation:
                        Thumb b, b.w; RISC-V j, or the jr of a relocated auipc pair) count too
                        unless they provably go to the return address the function was entered
                        with, with sp back at its entry value (the taint pass, below)
  helper_calls          a call relocation to a double-underscore symbol or memcpy/memset/memmove
  indexed_memory        a load or store whose address register (or Thumb index register) holds a
                        value derived from data (below); and a call or tail call with an argument
                        register derived from data that the callee reads (below)
  pointer_as_data       an argument register read as data rather than used as an address: a
                        pointer argument the optimizer promoted to the value it points at. Read
                        as data: by an instruction computing a new value from it; by a copy or
                        immediate offset of it that writes or may write a condition flag (movs,
                        adds, subs), whose flags are then a function of it; as an index
                        register; or stored anywhere but a slot of the frame
  foreign_refs          a gated function referring to a function outside the core (an outlined
                        sequence, a caller's code), or calling a symbol the object does not
                        define
  inlined_core          a function outside the core referring to a core function that is not a
                        listed entry point: an entry's body was inlined into that caller
  missing_entries       a listed entry point with no symbol in the object (inlined everywhere)
  callers_not_calling   a listed caller that does not reach the entry point it must call, by a
                        relocation of its own or through functions outside the core; a caller is
                        found by its name or, failing that, by the last components of a
                        qualified name (`root_x.g1_control` for `g1_control`), and must be found
                        exactly once
  scrub_short           the deepest chain below a caller of the scrub function, over its other
                        callees, plus --scrub-margin, needs more stack than the scrub function
                        writes without a gap below its entry sp. The written bytes come from running the scrub
                        function's code: it takes no input, so every value it computes is a
                        constant or sp plus a constant and every branch is decided. A scrub
                        whose code this cannot follow fails
  recursive, unparsed   a recursive call chain; an instruction or operand form the table does
                        not have, in a gated function or on the scrub's chain (the scrub
                        function, its callers and everything those callers reach); in a gated
                        function, a local jump (`b` or `j` without a relocation), a call without
                        a relocation, or data; and a write to sp that is not a constant
                        adjustment of sp itself (RISC-V addi sp, sp, imm; Thumb add/sub sp,
                        [sp,] #imm, push, pop, vpush, vpop, and sp-based load, store, ldm and stm
                        with an immediate or no writeback); sp copied from or computed in
                        another register, or loaded, is unparsed even where it restores a frame
                        pointer

indexed_memory is a taint pass over each gated function's code in listing order, exact because
G1 also fails any branch and any local jump, so a passing function is one basic block. Clean at
entry: sp, pc, zero, gp, tp and the argument registers (every core function takes pointers and
returns a mask); everything else, the flags included, is data. Constants (lui, auipc, li, movw,
mov #imm, literal-pool loads) are clean. A register copied, or offset by an immediate, from a
clean one is clean. A load is clean only when it reloads a stack slot of the frame that a clean
register was stored to; slots are tracked through every register holding sp + c. Any other
result, a flag included, is dirty when any register or flag it reads is; a conditional write
keeps a dirty destination dirty. A load or store through a dirty base register, or with a dirty
index register, counts. A spilled pointer the pass cannot follow is therefore a false positive
(the gate fails), never a pass.

Calls take their arguments as clean pointers: at a call or tail call, every argument register
the callee reads that is not clean counts as indexed_memory, an address formed from data. The
registers checked are those the callee's code reads before writing them, through its own calls
and tail calls; all of them when the callee is not in the listing or is on a recursive chain.

Calls (compiler ABI): a call dirties the caller-saved registers and the flags. It writes the
caller's frame only through the frame pointers that reached it, each by at most 32 bytes (each
core pointer parameter is `*L`, `*const L`, `*[32]u8` or `*const [32]u8`), so it dirties the 32
bytes behind every escaped frame pointer and unmarks nothing else in the frame. That holds for
code a compiler emitted to the ABI; it is not a property G1 checks, and it does not hold for
hand-written asm.

The same pass follows the return address. lr or ra holds it at entry; a register copy keeps it;
a 4-byte-aligned 32-bit store of it to a slot of the frame marks the slot, and a load from a
marked slot restores it. A slot is unmarked once sp is above it after any instruction (an
exception may overwrite it), even if sp later comes back down. A call clobbers lr and ra. A
store into a slot unmarks it, as does a call that may write it through an escaped frame pointer.
A store the pass cannot place inside the function's own frame at a known 4-byte-aligned slot
unmarks every slot: a misaligned word store, a narrower store crossing a slot boundary, a store
at or above the entry sp, a store through a register that is neither sp-based nor an argument
pointer, and a store through an argument pointer with a register offset. A store through an argument pointer at an immediate offset
writes the caller's memory and unmarks nothing (compiler ABI, as for calls). A return or tail
call counts as an indirect jump unless its target is a register or slot holding the return
address and sp is back at its entry value.
"""
import re
import sys

listing, arch = sys.argv[1], sys.argv[2]
opts = {}
args = sys.argv[3:]
while args:
    k = args.pop(0)
    opts[k] = args.pop(0)
core_prefix = opts.get('--core')
entries = [e for e in opts.get('--entries', '').split(',') if e]
callers = [tuple(p.split('=')) for p in opts.get('--callers', '').split(',') if p]
scrub_name = opts.get('--scrub')
# Bytes an interrupt taken at the chain's deepest point pushes below it (g1.py, TRAP_MARGIN): the
# scrub covers them too, since they hold the interrupted registers.
scrub_margin = int(opts.get('--scrub-margin', '0'))

sym_re = re.compile(r'^([0-9a-f]+) <(.+)>:$')
section_re = re.compile(r'^Disassembly of section (.+):$')
# An assembler-local label (`.L0 `, `.Ltmp3`), which some llvm-objdump versions (LLVM 18 on RV32)
# print as a symbol header inside a function.
label_re = re.compile(r'^\.L(tmp)?\d*\s*$')
insn_re = re.compile(r'^\s+([0-9a-f]+):\s+(\S+)\s*(.*)$')
reloc_re = re.compile(r'^\s+([0-9a-f]+):\s+(R_[A-Z0-9_]+)\s+(\S+)')
data_re = re.compile(r'\s\.(word|short|byte|long|hword|2byte|4byte)\b')

CALL_RELOCS = {'R_RISCV_CALL', 'R_RISCV_CALL_PLT', 'R_RISCV_JAL', 'R_ARM_THM_CALL',
               'R_ARM_THM_JUMP24', 'R_ARM_THM_JUMP19', 'R_ARM_THM_JUMP11', 'R_ARM_CALL',
               'R_ARM_JUMP24'}
RV_PAIR_RELOCS = {'R_RISCV_CALL', 'R_RISCV_CALL_PLT'}
THUMB_CALL_RELOCS = {'R_ARM_THM_CALL'}
THUMB_JUMP_RELOCS = {'R_ARM_THM_JUMP24', 'R_ARM_THM_JUMP19', 'R_ARM_THM_JUMP11'}
GATED_KINDS = ('conditional_branches', 'it_blocks', 'indirect_jumps', 'helper_calls',
               'indexed_memory', 'pointer_as_data', 'foreign_refs')

# Flags, as registers of the taint pass.
NZCV = ('flag_n', 'flag_z', 'flag_c', 'flag_v')
NZ = ('flag_n', 'flag_z')
FLAG_C = 'flag_c'
FLAG_Q = 'flag_q'
FLAG_GE = 'flag_ge'
FPSCR = 'fpscr'
ALL_FLAGS = NZCV + (FLAG_Q, FLAG_GE)


class Sem:
    """What one instruction does. `writes` happen; `may` may happen (a conditional form, or a
    flag an instruction sets only for some operand values). Memory accesses are `Mem`. `sp` is
    the bytes it lowers sp by (0 when it does not lower it) or None for a write to sp G1 cannot
    prove to be a constant adjustment of sp itself. `kind` is one of: alu (each written register
    is a function of every read one), copy (`pairs` of destination and source), addimm (`dst` =
    `src` + `delta`), const, mem, call, tail, ret, jump (a `b` or `j`, a tail call when it carries
    a jump relocation), cbranch, it, indirect, nop, data. `err` is set when the table does not
    have the instruction."""

    def __init__(self, kind='alu', reads=(), writes=(), may=(), err=None):
        self.kind = kind
        self.reads = list(reads)
        self.writes = list(writes)
        self.may = list(may)
        self.err = err
        self.mem = []
        self.sp = 0
        self.pairs = []
        self.dst = self.src = None
        self.delta = 0
        self.ret_reg = None  # the register a ret or tail call goes through (lr, ra)
        self.cond = False
        self.pair_reg = None  # RV: the auipc's register this jalr/jr pairs with
        self.pair_call = False  # RV: that jalr links ra (a call, not a tail call)
        self.tail_too = False  # Thumb: a conditional branch with a jump relocation


class Mem:
    """One memory access: `load`, the address (`base` + `off`, or `base` + `index` when `off` is
    None), `width` bytes per register, `regs` in address order from the access's start, and the
    base's writeback: `wb` bytes added to it after the access (`pre` when the access uses the
    written-back address)."""

    def __init__(self, load, base, off, index, width, regs, wb=None, pre=False, down=False):
        self.load, self.base, self.off, self.index = load, base, off, index
        self.width, self.regs, self.wb, self.pre, self.down = width, regs, wb, pre, down


def unparsed(why):
    return Sem('nop', err=why)


def imm(s):
    return int(s.strip().lstrip('#'), 0)


def split_ops(ops):
    """Top-level operands, commas inside [] and {} kept."""
    out, depth, cur = [], 0, ''
    for ch in ops:
        if ch in '[{':
            depth += 1
        elif ch in ']}':
            depth -= 1
        if ch == ',' and depth == 0:
            out.append(cur.strip())
            cur = ''
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


IMM_RE = re.compile(r'^#-?(0x[0-9a-f]+|\d+)$')
NUM_RE = re.compile(r'^-?(0x[0-9a-f]+|\d+)$')

# ---------------------------------------------------------------- Thumb-2 (Cortex-M4, M33) ----

ARM_CONDS = ('eq', 'ne', 'cs', 'hs', 'cc', 'lo', 'mi', 'pl', 'vs', 'vc', 'hi', 'ls', 'ge', 'lt',
             'gt', 'le', 'al')
ARM_ALIAS = {'r13': 'sp', 'r14': 'lr', 'r15': 'pc', 'ip': 'r12', 'fp': 'r11', 'sl': 'r10',
             'sb': 'r9'}
ARM_CORE_RE = re.compile(r'^(r1[0-5]|r[0-9]|sp|lr|pc|ip|fp|sl|sb)$')
ARM_S_RE = re.compile(r'^s([0-9]|[12][0-9]|3[01])$')
ARM_D_RE = re.compile(r'^d([0-9]|1[0-5])$')
ARM_CALLER_SAVED = {'r0', 'r1', 'r2', 'r3', 'r12', 'lr'} | {f's{i}' for i in range(16)} \
    | set(ALL_FLAGS) | {FPSCR}
ARM_ARGS = ['r0', 'r1', 'r2', 'r3']


def arm_reg(tok):
    """The core register a token names, or None."""
    tok = tok.strip()
    if ARM_CORE_RE.match(tok):
        return ARM_ALIAS.get(tok, tok)
    return None


def arm_fp(tok):
    """The s registers an s or d register token names, or None."""
    tok = tok.strip()
    if ARM_S_RE.match(tok):
        return [tok]
    m = ARM_D_RE.match(tok)
    if m:
        n = int(m.group(1))
        return [f's{2 * n}', f's{2 * n + 1}']
    return None


SHIFT_RE = re.compile(r'^(lsl|lsr|asr|ror)\s+#-?(0x[0-9a-f]+|\d+)$')


def arm_shift(tok):
    """'shift' for an immediate shift, 'rrx' (reads C), or None."""
    if SHIFT_RE.match(tok):
        return 'shift'
    if tok == 'rrx':
        return 'rrx'
    return None


def arm_list(tok):
    """The registers of a `{...}` list, d registers as their s pairs, in address order; None
    when a member is not a register."""
    if not (tok.startswith('{') and tok.endswith('}')):
        return None
    out = []
    for part in tok[1:-1].split(','):
        part = part.strip()
        if '-' in part:
            a, b = (x.strip() for x in part.split('-'))
            if a[0] != b[0] or a[0] not in 'rsd':
                return None
            names = [f'{a[0]}{i}' for i in range(int(a[1:]), int(b[1:]) + 1)]
        else:
            names = [part]
        for n in names:
            r = arm_reg(n)
            if r is not None:
                out.append(r)
                continue
            fp = arm_fp(n)
            if fp is None:
                return None
            out += fp
    return out


MEM_RE = re.compile(r'^\[([^\]]*)\](!?)$')


def arm_mem_operand(tok):
    """(base, off, index, pre_writeback) of `[rn]`, `[rn, #imm]`, `[rn, #imm]!`, `[rn, rm]`,
    `[rn, rm, lsl #n]`; None for any other form."""
    m = MEM_RE.match(tok)
    if not m:
        return None
    parts = [p.strip() for p in m.group(1).split(',')]
    base = arm_reg(parts[0])
    if base is None:
        return None
    bang = bool(m.group(2))
    if len(parts) == 1:
        return base, 0, None, bang
    if len(parts) == 2 and IMM_RE.match(parts[1]):
        return base, imm(parts[1]), None, bang
    idx = arm_reg(parts[1])
    if idx is None or idx in ('sp', 'pc') or bang:
        return None
    if len(parts) == 2 or (len(parts) == 3 and re.match(r'^lsl\s+#[0-3]$', parts[2])):
        return base, None, idx, False
    return None


ARM_DP_ARITH = {'add', 'adc', 'sub', 'sbc', 'rsb'}
ARM_DP_LOGIC = {'and', 'eor', 'orr', 'orn', 'bic'}
ARM_SHIFTS = {'lsl', 'lsr', 'asr', 'ror'}
ARM_LOADS = {'ldr': 4, 'ldrb': 1, 'ldrh': 2, 'ldrsb': 1, 'ldrsh': 2}
ARM_STORES = {'str': 4, 'strb': 1, 'strh': 2}
ARM_MULTI = {'ldm': (True, False), 'ldmia': (True, False), 'ldmfd': (True, False),
             'ldmdb': (True, True), 'ldmea': (True, True),
             'stm': (False, False), 'stmia': (False, False), 'stmea': (False, False),
             'stmdb': (False, True), 'stmfd': (False, True)}
ARM_VMULTI = {'vldm': (True, False), 'vldmia': (True, False), 'vldmdb': (True, True),
              'vstm': (False, False), 'vstmia': (False, False), 'vstmdb': (False, True)}
ARM_LONG_MUL = {'umull': False, 'smull': False, 'umlal': True, 'smlal': True, 'umaal': True,
                'smlalbb': True, 'smlalbt': True, 'smlaltb': True, 'smlaltt': True,
                'smlald': True, 'smlaldx': True, 'smlsld': True, 'smlsldx': True}
ARM_UNARY = {'clz', 'rev', 'rev16', 'revsh', 'rbit'}
ARM_EXTEND = {'uxtb', 'uxth', 'sxtb', 'sxth'}
ARM_EXTEND_ADD = {'uxtab', 'uxtah', 'sxtab', 'sxtah'}
ARM_NOPS = {'nop', 'dmb', 'dsb', 'isb'}
VFP_3 = {'vadd', 'vsub', 'vmul', 'vnmul', 'vdiv'}
VFP_ACC = {'vmla', 'vmls', 'vnmla', 'vnmls', 'vfma', 'vfms', 'vfnma', 'vfnms'}
VFP_2 = {'vneg', 'vabs', 'vsqrt'}


def arm_base(mn):
    """(base mnemonic, data type suffix, condition) of a Thumb mnemonic, with .w/.n dropped;
    the condition is stripped only when what remains is a table mnemonic."""
    m = mn
    for s in ('.w', '.n'):
        if m.endswith(s):
            m = m[:-2]
    dt = ''
    if m.startswith('v') and '.' in m:
        m, dt = m.split('.', 1)
    if arm_known(m):
        return m, dt, None
    if m[-2:] in ARM_CONDS and arm_known(m[:-2]) and m[:-2] != 'it':
        return m[:-2], dt, m[-2:]
    return m, dt, None


ARM_FLAGGABLE = ARM_DP_ARITH | ARM_DP_LOGIC | ARM_SHIFTS | {'mov', 'mvn', 'mul', 'neg', 'rrx'}


def arm_known(b):
    """A mnemonic of the Thumb-2 table, without width or condition suffix."""
    return b in ARM_DP_ARITH or b in ARM_DP_LOGIC or b in ARM_SHIFTS or b in ARM_LOADS \
        or b in ARM_STORES or b in ARM_MULTI or b in ARM_VMULTI or b in ARM_LONG_MUL \
        or b in ARM_UNARY or b in ARM_EXTEND or b in ARM_EXTEND_ADD or b in ARM_NOPS \
        or b in VFP_3 or b in VFP_ACC or b in VFP_2 \
        or b in ('mov', 'mvn', 'movw', 'movt', 'cmp', 'cmn', 'tst', 'teq', 'mul', 'mla', 'mls',
                 'neg', 'rrx', 'adr', 'addw', 'subw', 'ubfx', 'sbfx', 'bfi', 'bfc', 'sel', 'mrs',
                 'msr', 'b', 'bl', 'blx', 'bx', 'cbz', 'cbnz', 'tbb', 'tbh', 'ldrd', 'strd',
                 'push', 'pop', 'vpush', 'vpop', 'vldr', 'vstr', 'vmov', 'vcmp', 'vcmpe',
                 'vmrs', 'vcvt', 'trap', 'udf') \
        or bool(re.match(r'^it[te]{0,3}$', b)) \
        or (b.endswith('s') and b[:-1] in ARM_FLAGGABLE)


def decode_thumb(mn, ops):
    if data_re.search(' ' + mn + ' ' + ops):
        return Sem('data')
    b, dt, cond = arm_base(mn)
    s = decode_thumb_base(b, dt, split_ops(ops), ops)
    if cond is not None and s.err is None:
        if s.kind == 'jump':
            s.kind = 'cbranch'
        s.cond = True
        s.reads += list(NZCV)
        s.may += s.writes
        s.writes = []
    return s


def thumb_flag_writes(b, base, logic):
    """Flags a flag-setting form writes: arithmetic sets NZCV; logical, move and shift forms set
    N and Z, and C only for some operands (may)."""
    if not b.endswith('s') or b == base:
        return [], []
    if logic:
        return list(NZ), [FLAG_C]
    return list(NZCV), []


def decode_thumb_base(b, dt, o, raw):
    R = arm_reg
    n = len(o)
    flag_base = b[:-1] if b.endswith('s') and b[:-1] in ARM_FLAGGABLE else b

    # --- data processing, two or three operands, an optional immediate shift.
    if flag_base in ARM_DP_ARITH or flag_base in ARM_DP_LOGIC or flag_base in ('addw', 'subw'):
        logic = flag_base in ARM_DP_LOGIC
        fw, fm = thumb_flag_writes(b, flag_base, logic)
        carry_in = [FLAG_C] if flag_base in ('adc', 'sbc') else []
        rd = R(o[0]) if n else None
        if rd is None:
            return unparsed('no destination register')
        rest = o[1:]
        if len(rest) == 1:  # two-operand form: rd is also read
            rest = [o[0]] + rest
        if len(rest) == 3 and arm_shift(rest[2]):
            sh = arm_shift(rest[2])
            rest = rest[:2]
            if sh == 'rrx':
                carry_in = carry_in + [FLAG_C]
            if logic and fw:
                fm = [FLAG_C]
        if len(rest) != 2:
            return unparsed('operand form')
        rn = R(rest[0])
        if rn is None:
            return unparsed('operand form')
        if IMM_RE.match(rest[1]):
            v = imm(rest[1])
            if flag_base in ('add', 'addw', 'sub', 'subw') and not carry_in:
                s = Sem('addimm', reads=[rn], writes=[rd] + fw, may=fm)
                s.dst, s.src = rd, rn
                s.delta = v if flag_base in ('add', 'addw') else -v
                s.sp = thumb_sp(rd, rn, s.delta)
                if rd == 'pc':
                    return Sem('indirect', reads=[rn])
                return s
            s = Sem('alu', reads=[rn] + carry_in, writes=[rd] + fw, may=fm)
        else:
            rm = R(rest[1])
            if rm is None:
                return unparsed('operand form')
            s = Sem('alu', reads=[rn, rm] + carry_in, writes=[rd] + fw, may=fm)
        if rd == 'pc':
            return Sem('indirect', reads=s.reads)
        s.sp = None if rd == 'sp' else 0
        return s

    if flag_base in ARM_SHIFTS:
        fw, fm = thumb_flag_writes(b, flag_base, True)
        rd = R(o[0]) if n else None
        if rd is None or n not in (2, 3):
            return unparsed('operand form')
        if n == 2:  # lsls rdn, rm
            rm = R(o[1])
            if rm is None:
                return unparsed('operand form')
            reads = [rd, rm]
        elif IMM_RE.match(o[2]):
            rm = R(o[1])
            if rm is None:
                return unparsed('operand form')
            reads = [rm]
        else:
            rn, rm = R(o[1]), R(o[2])
            if rn is None or rm is None:
                return unparsed('operand form')
            reads = [rn, rm]
        s = Sem('alu', reads=reads, writes=[rd] + fw, may=fm)
        s.sp = None if rd == 'sp' else 0
        return Sem('indirect', reads=reads) if rd == 'pc' else s

    if flag_base == 'rrx':
        rd, rm = (R(o[0]), R(o[1])) if n == 2 else (None, None)
        if rd is None or rm is None:
            return unparsed('operand form')
        fw = list(NZCV[:3]) if b.endswith('s') else []
        s = Sem('alu', reads=[rm, FLAG_C], writes=[rd] + fw)
        s.sp = None if rd == 'sp' else 0
        return Sem('indirect', reads=[rm]) if rd == 'pc' else s

    if flag_base in ('mov', 'mvn', 'neg'):
        fw, fm = thumb_flag_writes(b, flag_base, flag_base != 'neg')
        rd = R(o[0]) if n else None
        if rd is None or n not in (2, 3):
            return unparsed('operand form')
        if flag_base == 'neg':
            rm = R(o[1])
            if rm is None or n != 2:
                return unparsed('operand form')
            s = Sem('alu', reads=[rm], writes=[rd] + list(NZCV) if b.endswith('s') else [rd])
        elif IMM_RE.match(o[1]) and n == 2:
            s = Sem('const', writes=[rd] + fw, may=fm)
        else:
            rm = R(o[1])
            if rm is None:
                return unparsed('operand form')
            extra = []
            if n == 3:
                sh = arm_shift(o[2])
                if sh is None:
                    return unparsed('operand form')
                extra = [FLAG_C] if sh == 'rrx' else []
            if flag_base == 'mov' and n == 2:
                if rd == 'pc':
                    if rm == 'lr':
                        s = Sem('ret', reads=['lr'])
                        s.ret_reg = 'lr'
                        return s
                    return Sem('indirect', reads=[rm])
                s = Sem('copy', reads=[rm], writes=fw, may=fm)
                s.pairs = [(rd, rm)]
                s.sp = None if rd == 'sp' else 0
                return s
            s = Sem('alu', reads=[rm] + extra, writes=[rd] + fw, may=fm)
        if rd == 'pc':
            return Sem('indirect', reads=s.reads)
        s.sp = None if rd == 'sp' else 0
        return s

    if b in ('movw', 'movt'):
        rd = R(o[0]) if n == 2 else None
        if rd is None or not IMM_RE.match(o[1]):
            return unparsed('operand form')
        s = Sem('const', writes=[rd]) if b == 'movw' else Sem('alu', reads=[rd], writes=[rd])
        s.sp = None if rd == 'sp' else 0
        return Sem('indirect') if rd == 'pc' else s

    if b == 'adr':
        rd = R(o[0]) if n == 2 else None
        if rd is None or rd in ('sp', 'pc'):
            return unparsed('operand form')
        return Sem('const', writes=[rd])

    if b in ('cmp', 'cmn', 'tst', 'teq'):
        if n not in (2, 3) or R(o[0]) is None:
            return unparsed('operand form')
        reads = [R(o[0])]
        fw, fm = (list(NZCV), []) if b in ('cmp', 'cmn') else (list(NZ), [FLAG_C])
        if IMM_RE.match(o[1]) and n == 2:
            pass
        elif R(o[1]) is not None:
            reads.append(R(o[1]))
            if n == 3:
                sh = arm_shift(o[2])
                if sh is None:
                    return unparsed('operand form')
                if sh == 'rrx':
                    reads.append(FLAG_C)
        else:
            return unparsed('operand form')
        return Sem('alu', reads=reads, writes=fw, may=fm)

    if flag_base == 'mul' or b in ('mla', 'mls'):
        want = 3 if flag_base == 'mul' else 4
        regs = [R(x) for x in o]
        if n != want or None in regs or 'pc' in regs or 'sp' in regs:
            return unparsed('operand form')
        fw = list(NZ) if b == 'muls' else []
        return Sem('alu', reads=regs[1:], writes=[regs[0]] + fw)

    if b in ARM_LONG_MUL:
        regs = [R(x) for x in o]
        if n != 4 or None in regs or 'pc' in regs or 'sp' in regs or regs[0] == regs[1]:
            return unparsed('operand form')
        reads = regs[2:] + (regs[:2] if ARM_LONG_MUL[b] else [])
        return Sem('alu', reads=reads, writes=regs[:2])

    if b in ARM_UNARY or b in ARM_EXTEND or b in ARM_EXTEND_ADD:
        want = 3 if b in ARM_EXTEND_ADD else 2
        rot = n == want + 1 and b not in ARM_UNARY and re.match(r'^ror\s+#(8|16|24)$', o[-1])
        if n != want and not rot:
            return unparsed('operand form')
        regs = [R(x) for x in o[:want]]
        if None in regs or 'pc' in regs or 'sp' in regs:
            return unparsed('operand form')
        return Sem('alu', reads=regs[1:], writes=[regs[0]])

    if b in ('ubfx', 'sbfx', 'bfi'):
        regs = [R(x) for x in o[:2]] if n == 4 else [None]
        if None in regs or 'pc' in regs or 'sp' in regs or not all(IMM_RE.match(x) for x in o[2:]):
            return unparsed('operand form')
        reads = [regs[1]] + ([regs[0]] if b == 'bfi' else [])
        return Sem('alu', reads=reads, writes=[regs[0]])

    if b == 'bfc':
        rd = R(o[0]) if n == 3 else None
        if rd is None or rd in ('pc', 'sp') or not all(IMM_RE.match(x) for x in o[1:]):
            return unparsed('operand form')
        return Sem('alu', reads=[rd], writes=[rd])

    if b == 'sel':
        regs = [R(x) for x in o]
        if n != 3 or None in regs or 'pc' in regs or 'sp' in regs:
            return unparsed('operand form')
        return Sem('alu', reads=regs[1:] + [FLAG_GE], writes=[regs[0]])

    if b == 'mrs':
        rd = R(o[0]) if n == 2 else None
        if rd is None or rd in ('sp', 'pc') or o[1].lower() != 'apsr':
            return unparsed('mrs of anything but the APSR')
        return Sem('alu', reads=list(ALL_FLAGS), writes=[rd])

    if b == 'msr':
        rn = R(o[1]) if n == 2 else None
        dest = o[0].lower() if n else ''
        writes = {'apsr_nzcvq': list(NZCV) + [FLAG_Q], 'apsr_g': [FLAG_GE],
                  'apsr_nzcvqg': list(ALL_FLAGS)}.get(dest)
        if rn is None or writes is None:
            return unparsed('msr to anything but the APSR flags')
        return Sem('alu', reads=[rn], writes=writes)

    if b in ARM_NOPS:
        if b == 'nop' and n == 0 or b != 'nop' and (n == 0 or o == ['sy']):
            return Sem('nop')
        return unparsed('operand form')

    if b in ('trap', 'udf'):
        return Sem('nop')

    if re.match(r'^it[te]{0,3}$', b):
        return Sem('it', reads=list(NZCV))

    if b == 'b':
        if n != 1 or not NUM_RE.match(o[0]):
            return unparsed('operand form')
        s = Sem('jump')
        s.ret_reg = 'lr'
        return s

    if b in ('cbz', 'cbnz'):
        rn = R(o[0]) if n == 2 else None
        if rn is None:
            return unparsed('operand form')
        return Sem('cbranch', reads=[rn])

    if b == 'bl':
        if n != 1 or not NUM_RE.match(o[0]):
            return unparsed('operand form')
        return Sem('call')

    if b in ('bx', 'blx'):
        rm = R(o[0]) if n == 1 else None
        if rm is None:
            return unparsed('operand form')
        if b == 'bx' and rm == 'lr':
            s = Sem('ret', reads=['lr'])
            s.ret_reg = 'lr'
            return s
        return Sem('indirect', reads=[rm])

    if b in ('tbb', 'tbh'):
        return Sem('indirect')

    if b in ARM_LOADS or b in ARM_STORES or b in ('ldrd', 'strd'):
        load = b in ARM_LOADS or b == 'ldrd'
        width = ARM_LOADS.get(b) or ARM_STORES.get(b) or 4
        nregs = 2 if b in ('ldrd', 'strd') else 1
        if n < nregs + 1:
            return unparsed('operand form')
        data = [R(x) for x in o[:nregs]]
        if None in data:
            return unparsed('operand form')
        mo = arm_mem_operand(o[nregs])
        if mo is None:
            return unparsed('addressing form')
        base, off, index, bang = mo
        post = None
        if n == nregs + 2:
            if not IMM_RE.match(o[nregs + 1]) or bang or off != 0 or index is not None:
                return unparsed('addressing form')
            post = imm(o[nregs + 1])
        elif n != nregs + 1:
            return unparsed('operand form')
        if base == 'pc' and (not load or post is not None or bang or index is not None):
            return unparsed('addressing form')
        wb = post if post is not None else (off if bang else None)
        s = Sem('mem')
        s.mem.append(Mem(load, base, off, index, width, data, wb=wb, pre=bang))
        s.reads = [base] + ([index] if index else []) + ([] if load else data)
        s.writes = (data if load else []) + ([base] if wb is not None else [])
        if load and 'sp' in data:
            s.sp = None
        elif wb is not None and base == 'sp':
            s.sp = max(0, -wb)
        if load and 'pc' in data:
            if data == ['pc'] and base == 'sp' and post == 4 and width == 4:
                s.kind = 'mem'  # pop {pc}: the return check happens on the load
                s.ret_reg = 'pc'
            else:
                return Sem('indirect', reads=s.reads)
        return s

    if b in ARM_MULTI or b in ('push', 'pop') or b in ARM_VMULTI or b in ('vpush', 'vpop'):
        if b in ('push', 'pop', 'vpush', 'vpop'):
            if n != 1:
                return unparsed('operand form')
            base, wbf, lst = 'sp', True, arm_list(o[0])
            load, down = b in ('pop', 'vpop'), b in ('push', 'vpush')
        else:
            if n != 2:
                return unparsed('operand form')
            head = o[0]
            wbf = head.endswith('!')
            base = R(head.rstrip('!'))
            lst = arm_list(o[1])
            load, down = (ARM_MULTI.get(b) or ARM_VMULTI.get(b))
        if base is None or lst is None or not lst or base == 'pc':
            return unparsed('operand form')
        fp_list = b.startswith('v')
        if fp_list != all(r.startswith('s') for r in lst) or \
                (not fp_list and any(r.startswith('s') for r in lst)):
            return unparsed('operand form')
        size = 4 * len(lst)
        wb = (-size if down else size) if wbf else None
        if wbf and base in lst:
            return unparsed('base register in its own writeback list')
        s = Sem('mem')
        s.mem.append(Mem(load, base, -size if down else 0, None, 4, lst, wb=wb, pre=down,
                         down=down))
        s.reads = [base] + ([] if load else lst)
        s.writes = (lst if load else []) + ([base] if wb is not None else [])
        if load and 'sp' in lst:
            s.sp = None
        elif wb is not None and base == 'sp':
            s.sp = max(0, -wb)
        if load and 'pc' in lst:
            if base == 'sp' and wbf and not down:
                s.ret_reg = 'pc'
            else:
                return Sem('indirect', reads=s.reads)
        return s

    if b in ('vldr', 'vstr'):
        fp = arm_fp(o[0]) if n == 2 else None
        mo = arm_mem_operand(o[1]) if n == 2 else None
        if fp is None or mo is None or mo[2] is not None or mo[3]:
            return unparsed('operand form')
        base, off = mo[0], mo[1]
        load = b == 'vldr'
        if base == 'pc' and not load:
            return unparsed('addressing form')
        s = Sem('mem')
        s.mem.append(Mem(load, base, off, None, 4, fp))
        s.reads = [base] + ([] if load else fp)
        s.writes = fp if load else []
        return s

    if b == 'vmov':
        return decode_vmov(dt, o)

    if b in VFP_3 or b in VFP_ACC or b in VFP_2:
        want = 2 if b in VFP_2 else 3
        regs = [arm_fp(x) for x in o]
        if n != want or None in regs or dt not in ('f32', 'f64'):
            return unparsed('operand form')
        reads = sum(regs[1:], []) + (regs[0] if b in VFP_ACC else [])
        return Sem('alu', reads=reads + [FPSCR], writes=regs[0], may=[FPSCR])

    if b in ('vcmp', 'vcmpe'):
        a = arm_fp(o[0]) if n == 2 else None
        if a is None or dt not in ('f32', 'f64'):
            return unparsed('operand form')
        reads = a
        if arm_fp(o[1]) is not None:
            reads = reads + arm_fp(o[1])
        elif not re.match(r'^#0(\.0+(e\+00)?)?$', o[1]):
            return unparsed('operand form')
        return Sem('alu', reads=reads + [FPSCR], writes=[], may=[FPSCR])

    if b == 'vcvt':
        regs = [arm_fp(x) for x in o[:2]] if n in (2, 3) else [None]
        if None in regs or (n == 3 and not IMM_RE.match(o[2])):
            return unparsed('operand form')
        reads = regs[1] + (regs[0] if n == 3 else [])
        return Sem('alu', reads=reads + [FPSCR], writes=regs[0], may=[FPSCR])

    if b == 'vmrs':
        if n == 2 and o[0].lower() == 'apsr_nzcv' and o[1].lower() == 'fpscr':
            return Sem('alu', reads=[FPSCR], writes=list(NZCV))
        rt = R(o[0]) if n == 2 else None
        if rt is not None and rt not in ('sp', 'pc') and o[1].lower() == 'fpscr':
            return Sem('alu', reads=[FPSCR], writes=[rt])
        return unparsed('vmrs of anything but the FPSCR')

    return unparsed('not in the Thumb-2 table')


def decode_vmov(dt, o):
    R = arm_reg
    n = len(o)
    if n == 2:
        rd, rm = R(o[0]), R(o[1])
        fd, fm = arm_fp(o[0]), arm_fp(o[1])
        if fd is not None and o[1].startswith('#'):
            return Sem('const', writes=fd)
        if fd is not None and fm is not None and len(fd) == len(fm):
            s = Sem('copy')
            s.pairs = list(zip(fd, fm))
            return s
        if fd is not None and len(fd) == 1 and rm is not None and rm not in ('sp', 'pc'):
            s = Sem('copy')
            s.pairs = [(fd[0], rm)]
            return s
        if rd is not None and rd not in ('sp', 'pc') and fm is not None and len(fm) == 1:
            s = Sem('copy')
            s.pairs = [(rd, fm[0])]
            return s
        return unparsed('vmov form')
    if n == 3:  # vmov rt, rt2, dm | vmov dm, rt, rt2
        a, b2, c = R(o[0]), R(o[1]), arm_fp(o[2])
        if a and b2 and c and len(c) == 2 and a != b2 and not {a, b2} & {'sp', 'pc'}:
            s = Sem('copy')
            s.pairs = [(a, c[0]), (b2, c[1])]
            return s
        d, a, b2 = arm_fp(o[0]), R(o[1]), R(o[2])
        if d and a and b2 and len(d) == 2 and not {a, b2} & {'sp', 'pc'}:
            s = Sem('copy')
            s.pairs = [(d[0], a), (d[1], b2)]
            return s
        return unparsed('vmov form')
    if n == 4:  # vmov rt, rt2, sm, sm1 | vmov sm, sm1, rt, rt2
        a, b2 = R(o[0]), R(o[1])
        c, d = arm_fp(o[2]), arm_fp(o[3])
        if a and b2 and c and d and len(c) == 1 and len(d) == 1 and a != b2 \
                and not {a, b2} & {'sp', 'pc'}:
            s = Sem('copy')
            s.pairs = [(a, c[0]), (b2, d[0])]
            return s
        c, d = arm_fp(o[0]), arm_fp(o[1])
        a, b2 = R(o[2]), R(o[3])
        if a and b2 and c and d and len(c) == 1 and len(d) == 1 and not {a, b2} & {'sp', 'pc'}:
            s = Sem('copy')
            s.pairs = [(c[0], a), (d[0], b2)]
            return s
    return unparsed('vmov form')


def thumb_sp(rd, rn, delta):
    """sp effect of rd = rn + delta: a lowering of sp itself, nothing, or unparsed."""
    if rd != 'sp':
        return 0
    if rn != 'sp':
        return None
    return max(0, -delta)


# ---------------------------------------------------------------------------- RV32IMAC ----

RV_REGS = {'zero', 'ra', 'sp', 'gp', 'tp', 'fp'} | {f't{i}' for i in range(7)} \
    | {f's{i}' for i in range(12)} | {f'a{i}' for i in range(8)}
RV_COND = {'beq', 'bne', 'blt', 'bge', 'bltu', 'bgeu', 'beqz', 'bnez', 'blez', 'bgez', 'bltz',
           'bgtz', 'bgt', 'ble', 'bgtu', 'bleu'}
RV_R3 = {'add', 'sub', 'sll', 'slt', 'sltu', 'xor', 'srl', 'sra', 'or', 'and', 'mul', 'mulh',
         'mulhsu', 'mulhu'}
RV_I3 = {'slti', 'sltiu', 'xori', 'ori', 'andi', 'slli', 'srli', 'srai'}
RV_R2 = {'not', 'neg', 'seqz', 'snez', 'sltz', 'sgtz', 'zext.b'}
RV_LOADS = {'lw': 4, 'lh': 2, 'lhu': 2, 'lb': 1, 'lbu': 1}
RV_STORES = {'sw': 4, 'sh': 2, 'sb': 1}
RV_CALLER_SAVED = {'ra', 't0', 't1', 't2', 't3', 't4', 't5', 't6',
                   'a0', 'a1', 'a2', 'a3', 'a4', 'a5', 'a6', 'a7'}
RV_ARGS = [f'a{i}' for i in range(8)]


def rv_reg(tok):
    tok = tok.strip()
    if tok in RV_REGS:
        return 's0' if tok == 'fp' else tok
    return None


def rv_mem(tok):
    m = re.match(r'^(-?(?:0x[0-9a-f]+|\d+))?\((\w+)\)$', tok.strip())
    if not m or rv_reg(m.group(2)) is None:
        return None
    return rv_reg(m.group(2)), int(m.group(1), 0) if m.group(1) else 0


def rv_writes(rd):
    return [] if rd == 'zero' else [rd]


def decode_rv(mn, ops):
    if data_re.search(' ' + mn + ' ' + ops):
        return Sem('data')
    b = mn[2:] if mn.startswith('c.') else mn
    o = split_ops(ops)
    n = len(o)
    R = rv_reg
    if b in ('addi16sp',):
        if n == 2 and R(o[0]) == 'sp' and NUM_RE.match(o[1]):
            o, n, b = ['sp', 'sp', o[1]], 3, 'addi'
        else:
            return unparsed('operand form')
    if b in ('addi4spn', 'lwsp', 'swsp'):
        b = {'addi4spn': 'addi', 'lwsp': 'lw', 'swsp': 'sw'}[b]
    if b in RV_R3:
        regs = [R(x) for x in o]
        if n != 3 or None in regs:
            return unparsed('operand form')
        s = Sem('alu', reads=regs[1:], writes=rv_writes(regs[0]))
        s.sp = None if regs[0] == 'sp' else 0
        return s
    if b == 'addi' or b in RV_I3:
        regs = [R(x) for x in o[:2]] if n == 3 else [None]
        if None in regs or not NUM_RE.match(o[2]):
            return unparsed('operand form')
        if b == 'addi':
            s = Sem('addimm', reads=[regs[1]], writes=[])
            s.dst, s.src, s.delta = regs[0], regs[1], int(o[2], 0)
            s.sp = rv_sp(regs[0], regs[1], s.delta)
            return s
        s = Sem('alu', reads=[regs[1]], writes=rv_writes(regs[0]))
        s.sp = None if regs[0] == 'sp' else 0
        return s
    if b == 'mv':
        regs = [R(x) for x in o]
        if n != 2 or None in regs:
            return unparsed('operand form')
        s = Sem('copy')
        s.pairs = [(regs[0], regs[1])]
        s.sp = None if regs[0] == 'sp' else 0
        return s
    if b in ('li', 'lui', 'auipc'):
        rd = R(o[0]) if n == 2 else None
        if rd is None or not NUM_RE.match(o[1]):
            return unparsed('operand form')
        s = Sem('const', writes=rv_writes(rd))
        s.sp = None if rd == 'sp' else 0
        return s
    if b in RV_R2:
        regs = [R(x) for x in o]
        if n != 2 or None in regs:
            return unparsed('operand form')
        s = Sem('alu', reads=[regs[1]], writes=rv_writes(regs[0]))
        s.sp = None if regs[0] == 'sp' else 0
        return s
    if b in RV_LOADS or b in RV_STORES:
        load = b in RV_LOADS
        r = R(o[0]) if n == 2 else None
        mo = rv_mem(o[1]) if n == 2 else None
        if r is None or mo is None:
            return unparsed('operand form')
        s = Sem('mem')
        s.mem.append(Mem(load, mo[0], mo[1], None, RV_LOADS.get(b) or RV_STORES.get(b),
                         [r] if load and r != 'zero' or not load else []))
        s.reads = [mo[0]] + ([] if load else [r])
        s.writes = rv_writes(r) if load else []
        s.sp = None if load and r == 'sp' else 0
        return s
    if b in RV_COND:
        regs = [R(x) for x in o[:-1]]
        if n not in (2, 3) or None in regs or not NUM_RE.match(o[-1]):
            return unparsed('operand form')
        return Sem('cbranch', reads=regs)
    if b == 'j':
        if n != 1 or not NUM_RE.match(o[0]):
            return unparsed('operand form')
        s = Sem('jump')
        s.ret_reg = 'ra'
        return s
    if b == 'jal':
        if n == 1 and NUM_RE.match(o[0]):
            return Sem('call', writes=['ra'])
        if n == 2 and R(o[0]) == 'ra' and NUM_RE.match(o[1]):
            return Sem('call', writes=['ra'])
        if n == 2 and R(o[0]) == 'zero' and NUM_RE.match(o[1]):
            s = Sem('jump')
            s.ret_reg = 'ra'
            return s
        return unparsed('operand form')
    if b in ('ret', 'jr', 'jalr'):
        if b == 'ret':
            if n:
                return unparsed('operand form')
            rd, rs, off = 'zero', 'ra', 0
        elif b == 'jr' and n == 1 and R(o[0]):
            rd, rs, off = 'zero', R(o[0]), 0
        elif b == 'jalr' and n == 1 and R(o[0]):
            rd, rs, off = 'ra', R(o[0]), 0
        elif b == 'jalr' and n == 2 and R(o[0]) and rv_mem(o[1]):
            rd, (rs, off) = R(o[0]), rv_mem(o[1])
        elif b == 'jalr' and n == 3 and R(o[0]) and R(o[1]) and NUM_RE.match(o[2]):
            rd, rs, off = R(o[0]), R(o[1]), int(o[2], 0)
        else:
            return unparsed('operand form')
        if rd == 'zero' and rs == 'ra' and off == 0:
            s = Sem('ret', reads=['ra'])
            s.ret_reg = 'ra'
            return s
        s = Sem('indirect', reads=[rs])
        s.pair_reg = rs if off == 0 and rd in ('zero', 'ra') else None
        s.pair_call = rd == 'ra'
        return s
    if b == 'nop' and n == 0 or b in ('fence', 'fence.i', 'unimp'):
        return Sem('nop')
    return unparsed('not in the RV32IMAC table')


def rv_sp(rd, rs, delta):
    if rd != 'sp':
        return 0
    if rs != 'sp':
        return None
    return max(0, -delta)


# ------------------------------------------------------------------------- the listing ----

def new_func(section):
    return {'frame': 0, 'refs': set(), 'call_refs': set(), 'counts': {}, 'unparsed': [],
            'errs': [], 'insns': [], 'section': section}


funcs = {}
gate_counts = {}  # object-level failures (missing entries, callers, scrub)
problems = []
cur = None


def count(kind, f, where=None):
    f['counts'][kind] = f['counts'].get(kind, 0) + 1
    if where is not None:
        f.setdefault('where', []).append(f'{kind}: {where}')


def gate_fail(kind, why):
    gate_counts[kind] = gate_counts.get(kind, 0) + 1
    problems.append(why)


# The section a function's code is in, with -ffunction-sections: `.text.` and the function's
# own (qualified) name, `.L`-prefixed where the symbol is local; LLVM may insert a hotness prefix.
text_section_re = re.compile(r'^\.text\.(?:(?:unlikely|hot|startup|exit|split)\.)?(.*)$')


def core_name(name):
    return core_prefix is not None and \
        (name[2:] if name.startswith('.L') else name).startswith(core_prefix)


def is_core(name):
    """A function of the core: its code is in a section of the core's file, or its symbol has the
    core's prefix. The section decides for a core function exported under a name of its own."""
    if core_prefix is None:
        return False
    f = funcs.get(name)
    if f is not None and f['section']:
        m = text_section_re.match(f['section'])
        if m and core_name(m.group(1)):
            return True
    return core_name(name)


# Code G1 could not attribute to a function: each entry fails the listing (`unparsed`). With
# -ffunction-sections every function starts its own section at offset 0, so a header inside a
# section is a label within the function, or something G1 does not understand.
listing_errors = []
cur_section = None
for line in open(listing):
    line = line.rstrip('\n')
    m = section_re.match(line)
    if m:
        cur_section, cur = m.group(1), None
        continue
    m = sym_re.match(line)
    if m:
        addr, name = int(m.group(1), 16), m.group(2)
        if addr != 0 and cur is not None and label_re.match(name):
            continue
        if addr != 0 or label_re.match(name):
            listing_errors.append(f'symbol <{name}> at {addr:#x} in {cur_section}')
        if name in funcs:
            listing_errors.append(f'symbol <{name}> defined twice ({cur_section})')
        cur = funcs.setdefault(name, new_func(cur_section))
        continue
    if cur is None:
        if reloc_re.match(line) or insn_re.match(line):
            listing_errors.append(f'code outside a function in {cur_section}: {line.strip()}')
        continue
    m = reloc_re.match(line)
    if m:
        rtype, target = m.group(2), re.sub(r'(\+|-)0x[0-9a-f]+$', '', m.group(3))
        cur['refs'].add(target)
        if rtype in CALL_RELOCS:
            if target.startswith('__') or target in ('memcpy', 'memset', 'memmove'):
                count('helper_calls', cur)
            cur['call_refs'].add(target)
        if cur['insns'] and int(m.group(1), 16) >= cur['insns'][-1]['addr']:
            cur['insns'][-1]['relocs'].append(rtype)
            if rtype in CALL_RELOCS:
                cur['insns'][-1]['target'] = target
        continue
    m = insn_re.match(line)
    if not m:
        continue
    mn, ops = m.group(2), m.group(3)
    ops_nc = ops.split('<')[0].split('@')[0].strip()
    if data_re.search(line):
        mn, ops_nc = '.data', ''
    cur['insns'].append({'addr': int(m.group(1), 16), 'mn': mn, 'ops': ops_nc, 'relocs': [],
                         'line': line.strip()})

decode = decode_rv if arch == 'riscv32' else decode_thumb
for name, f in funcs.items():
    pair = None  # RV: the register of the last instruction when it was a relocated auipc
    pair_target = None
    for ins in f['insns']:
        s = Sem('data') if ins['mn'] == '.data' else decode(ins['mn'], ins['ops'])
        rel = ins['relocs']
        if s.kind == 'jump':
            jump_relocs = THUMB_JUMP_RELOCS if arch == 'thumb' else {'R_RISCV_JAL'}
            if set(rel) & jump_relocs:
                s.kind = 'tail'
            elif is_core(name) or core_prefix is None:
                s.err = s.err or 'local jump (no relocation)'
        elif s.kind == 'cbranch' and arch == 'thumb' and set(rel) & THUMB_JUMP_RELOCS:
            s.tail_too = True
        elif s.kind == 'call':
            want = THUMB_CALL_RELOCS if arch == 'thumb' else {'R_RISCV_JAL'}
            if not set(rel) & want and (is_core(name) or core_prefix is None):
                s.err = s.err or 'call without a relocation'
        elif s.kind == 'indirect' and arch == 'riscv32' and s.pair_reg is not None \
                and pair == s.pair_reg:
            ins['target'] = pair_target
            if s.pair_call:
                s.kind, s.writes = 'call', ['ra']
            else:
                s.kind = 'tail'
                s.ret_reg = 'ra'
        if s.kind == 'data' and (is_core(name) or core_prefix is None):
            s.err = s.err or 'data in a gated function'
        pair = pair_target = None
        if arch == 'riscv32' and ins['mn'] in ('auipc', 'c.auipc') and set(rel) & RV_PAIR_RELOCS:
            pair = rv_reg(split_ops(ins['ops'])[0])
            pair_target = ins.get('target')
        ins['sem'] = s
        if s.err:
            f['errs'].append(f'{ins["line"]} ({s.err})')
        elif s.sp is None:
            f['unparsed'].append(ins['line'])
        else:
            f['frame'] += s.sp
        if s.kind == 'cbranch':
            count('conditional_branches', f)
        elif s.kind == 'it':
            count('it_blocks', f)
        elif s.kind == 'indirect':
            count('indirect_jumps', f, ins['line'])


# ------------------------------------------------------------------------ the taint pass ----

def sem_writes(s):
    """The registers an instruction surely writes (a conditional form's are only `may`)."""
    out = list(s.writes)
    if s.kind == 'copy' and not s.cond:
        out += [d for d, _ in s.pairs]
    elif s.kind == 'addimm' and not s.cond:
        out.append(s.dst)
    return out


arg_memo = {}


def args_read(name, stack=()):
    """The argument registers function `name` reads before it writes them: the arity its code
    shows, a call or tail call reading those its callee reads. Every argument register when the
    function is not in the listing, or is on a recursive chain."""
    rv = arch == 'riscv32'
    all_args = RV_ARGS if rv else ARM_ARGS
    f = funcs.get(name)
    if f is None or name in stack:
        return set(all_args)
    if name in arg_memo:
        return arg_memo[name]
    live, written = set(), set()
    for ins in f['insns']:
        s = ins.get('sem')
        if s is None:
            continue
        reads = list(s.reads)
        if s.kind in ('call', 'tail'):
            reads += sorted(args_read(ins.get('target'), stack + (name,)))
        for r in reads:
            if r in all_args and r not in written:
                live.add(r)
        if s.kind == 'call':
            written |= set(all_args)
        written |= set(sem_writes(s))
    arg_memo[name] = live
    return live


class Frame:
    """Stack slots of one function, keyed by offset from the entry sp, with the taint of what was
    stored there. Registers holding sp + c are tracked (`spoff`), so a store through any of them
    updates its slot. A pointer into the frame that reaches a callee (an argument register at a
    call, or a pointer stored to memory) may be written by every later callee: each core pointer
    parameter is `*L`, `*const L`, `*[32]u8` or `*const [32]u8`, so each call taints the 32 bytes
    from every such escaped pointer. Unknown slots are tainted.

    `ret` holds the registers that provably hold the return address the function was entered
    with, and `slot_ret` the slots that do."""

    def __init__(self, ret_reg):
        self.spoff = {'sp': 0}
        self.slots = {}
        self.slot_ptr = {}
        self.slot_ret = {}
        self.escaped = set()
        self.ret = {ret_reg}

    def unmark_all(self):
        self.slot_ret.clear()

    def dirty_all(self):
        for a in list(self.slots):
            self.slots[a] = False
            self.slot_ptr[a] = False
        self.slot_ret.clear()

    def slot_is_ret(self, a):
        return a is not None and a % 4 == 0 and 'sp' in self.spoff \
            and a >= self.spoff['sp'] and self.slot_ret.get(a, False)

    def escape(self, reg):
        """A frame pointer (sp itself included, when stored) reached memory or a callee."""
        if reg in self.spoff:
            self.escaped.add(self.spoff[reg])

    def call(self, arg_regs):
        for r in arg_regs:
            self.escape(r)
        for lo in self.escaped:
            for a in range(lo & ~3, lo + 32, 4):
                self.slots[a] = False
                self.slot_ptr[a] = False
                self.slot_ret[a] = False

    def settle(self):
        """After each instruction: a slot below sp may be overwritten at any time (an exception
        frame), so it stays unmarked even if sp later comes back down over it."""
        for a in list(self.slot_ret):
            if 'sp' not in self.spoff or a < self.spoff['sp']:
                self.slot_ret[a] = False


def taint(f):
    rv = arch == 'riscv32'
    ret_reg = 'ra' if rv else 'lr'
    args_ = RV_ARGS if rv else ARM_ARGS
    caller_saved = RV_CALLER_SAVED if rv else ARM_CALLER_SAVED
    clean = set(args_) | ({'sp', 'zero', 'gp', 'tp'} if rv else {'sp', 'pc'})
    ptr = set(args_)
    fr = Frame(ret_reg)

    def is_clean(r):
        return r == 'zero' or r in clean

    def set_reg(r, c, p=False, off=None, ret=False, maybe=False):
        if r == 'zero':
            return
        if maybe:  # a conditional write: the old value may stay
            c = c and r in clean
            p = p and r in ptr
            off = off if fr.spoff.get(r) == off else None
            ret = ret and r in fr.ret
        (clean.add if c else clean.discard)(r)
        (ptr.add if p else ptr.discard)(r)
        if off is None:
            fr.spoff.pop(r, None)
        else:
            fr.spoff[r] = off
        (fr.ret.add if ret else fr.ret.discard)(r)

    def check_ret(ok, where):
        if not ok:
            count('indirect_jumps', f, f'{where}: not provably the entry return address')
        elif fr.spoff.get('sp') != 0:
            count('indirect_jumps', f, f'{where}: sp is not back at its entry value')

    for ins in f['insns']:
        fr.settle()
        s = ins['sem']
        where = f'{ins["mn"]} {ins["ops"]}'.strip()
        if s.err or s.kind in ('nop', 'data', 'indirect', 'it'):
            continue
        if s.kind == 'cbranch':
            if s.tail_too:
                check_ret('lr' in fr.ret, where)
            continue
        if s.kind == 'ret':
            check_ret(s.ret_reg in fr.ret, where)
            continue
        if s.kind in ('call', 'tail'):
            # The callee takes its argument registers as clean pointers (every core function
            # takes pointers): one derived from data is an address formed from data, as an
            # indexed load or store is.
            for r in sorted(args_read(ins.get('target'))):
                if not is_clean(r):
                    count('indexed_memory', f, f'{where}: argument {r} derived from data')
        if s.kind == 'tail':
            check_ret(s.ret_reg in fr.ret, where)
            continue
        if s.kind == 'call':
            fr.call(args_)
            for r in caller_saved:
                set_reg(r, False)
            continue
        if s.kind == 'mem':
            mem(s, f, fr, clean, ptr, set_reg, check_ret, where)
            continue
        # Register results. Flags and other written registers follow the alu rule.
        reads_clean = all(is_clean(r) for r in s.reads)
        if s.kind == 'copy':
            old = {src: (is_clean(src), src in ptr, fr.spoff.get(src), src in fr.ret)
                   for _, src in s.pairs}
            for dst, src in s.pairs:
                c, p, off, ret = old[src]
                set_reg(dst, c, p, off, ret, maybe=s.cond)
        elif s.kind == 'addimm':
            src = s.src
            off = fr.spoff[src] + s.delta if src in fr.spoff else None
            set_reg(s.dst, is_clean(src), src in ptr, off, False, maybe=s.cond)
        # An argument register read as data: by an instruction computing a new value from it, or
        # by a copy or offset that also sets the condition flags (`movs`, `adds`, `subs`), whose
        # flags are then a function of the value it holds.
        if s.kind != 'const' and any(r in ptr for r in s.reads) and \
                (s.kind not in ('copy', 'addimm') or set(s.writes + s.may) & set(ALL_FLAGS)):
            count('pointer_as_data', f, where)
        for r in s.writes:
            if s.kind == 'const':
                set_reg(r, True)
            elif s.kind in ('copy', 'addimm') and r in NZCV + (FLAG_Q, FLAG_GE):
                set_reg(r, reads_clean)
            elif s.kind not in ('copy', 'addimm') or r not in (s.dst,):
                set_reg(r, reads_clean)
        for r in s.may:
            set_reg(r, reads_clean, maybe=True)


def mem(s, f, fr, clean, ptr, set_reg, check_ret, where):
    for a in s.mem:
        base, index = a.base, a.index
        literal = base == 'pc'
        if not literal and (base not in clean or (index is not None and index not in clean)):
            count('indexed_memory', f, where)
        if index is not None and index in ptr:
            count('pointer_as_data', f, where)
        in_frame = base in fr.spoff and a.off is not None and index is None
        start = None
        if in_frame:
            start = fr.spoff[base] + (a.off if (a.pre or a.wb is None) else 0)
        loaded_pc = False
        for i, r in enumerate(a.regs):
            at = start + 4 * i if start is not None else None
            if a.load:
                if literal:
                    set_reg(r, True)
                    continue
                ok = at is not None and a.width == 4 and at % 4 == 0 and at < 0
                c = ok and fr.slots.get(at, False)
                p = c and fr.slot_ptr.get(at, False)
                ret = ok and fr.slot_is_ret(at)
                if r == 'pc':
                    loaded_pc = ret
                else:
                    set_reg(r, c, p, None, ret)
                continue
            # A store.
            # Placed: inside the frame, in one slot (a word store aligned, a narrower store not
            # crossing a slot boundary), wholly below the entry sp.
            if at is not None and at + a.width <= 0 and (at & ~3) == ((at + a.width - 1) & ~3):
                slot = at & ~3
                if a.width == 4:
                    fr.slots[slot] = r in clean
                    fr.slot_ptr[slot] = r in ptr
                    fr.slot_ret[slot] = r in fr.ret
                else:
                    fr.slots[slot] = False
                    fr.slot_ptr[slot] = False
                    fr.slot_ret[slot] = False
            elif base in ptr and base not in fr.spoff and a.off is not None and index is None:
                if r in ptr:
                    count('pointer_as_data', f, where)  # an argument stored as data
            else:
                # Not placed inside this frame at a known aligned slot.
                if r in ptr:
                    count('pointer_as_data', f, where)
                if at is not None and at < 0:  # a misaligned word store in the frame
                    for slot in (at & ~3, (at + a.width - 1) & ~3):
                        fr.slots[slot] = False
                        fr.slot_ptr[slot] = False
                    fr.unmark_all()
                elif at is not None:  # at or above the entry sp
                    fr.unmark_all()
                else:
                    fr.dirty_all()
            fr.escape(r)
        if a.wb is not None:
            if base in fr.spoff:
                fr.spoff[base] = fr.spoff[base] + a.wb
            else:
                fr.spoff.pop(base, None)
            fr.ret.discard(base)
        if s.ret_reg == 'pc':
            check_ret(loaded_pc, where)


gated = [n for n in funcs if core_prefix is None or is_core(n)]
for n in gated:
    taint(funcs[n])

# Call graph: every relocation to a function in the listing is an edge (calls, and conservatively
# address references such as literal-pool words); call relocations to other symbols are external.
for n, f in funcs.items():
    f['callees'] = {t for t in f['refs'] if t in funcs and t != n}

if core_prefix is not None:
    entry_syms = {}
    for e in entries:
        entry_syms[e] = {n for n in funcs if is_core(n) and n.split('.')[-1] == e}
        if not entry_syms[e]:
            gate_fail('missing_entries', f'missing entry: {e}')
    all_entries = set().union(*entry_syms.values()) if entry_syms else set()
    for n, f in funcs.items():
        for t in sorted(f['refs']):
            if is_core(n) and t in funcs and not is_core(t):
                count('foreign_refs', f)
                problems.append(f'core {n} refers to {t}')
            elif not is_core(n) and is_core(t) and t not in all_entries:
                # Any relocation counts: a call, or an address such as a literal-pool word
                # loaded and called through a register.
                count('inlined_core', f)
                problems.append(f'{n} refers to core internal {t}')
        for t in sorted(f['call_refs']):
            if is_core(n) and t not in funcs:
                count('foreign_refs', f)
                problems.append(f'core {n} calls {t}, which the object does not define')

    def reaches(name, want, seen):
        """The entry `want` is referred to by `name` or by a function outside the core that
        `name` reaches: a caller's helpers may stay out of line."""
        if name in seen:
            return False
        seen.add(name)
        f = funcs[name]
        if f['refs'] & want:
            return True
        return any(reaches(t, want, seen) for t in f['refs'] if t in funcs and not is_core(t))

    def plain(n):
        return n[2:] if n.startswith('.L') else n

    for c, e in callers:
        found = [n for n in funcs if plain(n) == c] or \
            [n for n in funcs if plain(n).endswith('.' + c)]
        if len(found) != 1:
            gate_fail('callers_not_calling', f'caller {c}: {len(found)} functions of that name')
        elif not reaches(found[0], entry_syms.get(e, set()), set()):
            gate_fail('callers_not_calling', f'caller {c} does not call {e}')

memo = {}
recursive = []


def deepest(name, stack):
    if name in stack:
        recursive.append(' -> '.join(stack + [name]))
        return 0, [name]
    if name in memo:
        return memo[name]
    f = funcs.get(name)
    if f is None:
        return 0, [name + '(external)']
    best, chain = 0, []
    for c in sorted(f['callees']):
        d, ch = deepest(c, stack + [name])
        if d > best:
            best, chain = d, ch
    memo[name] = (f['frame'] + best, [name] + chain)
    return memo[name]


def short(n):
    n = re.sub(r'\(\d+\)', '', n).replace('.L', '')
    return n[len(core_prefix):] if core_prefix and n.startswith(core_prefix) else n


def fmt_chain(ch):
    return ' -> '.join(f'{short(n)}[{funcs[n]["frame"] if n in funcs else "?"}]' for n in ch)


def reachable(name, seen):
    """`name` and every function in the listing it reaches."""
    if name in seen or name not in funcs:
        return seen
    seen.add(name)
    for c in funcs[name]['callees']:
        reachable(c, seen)
    return seen


# -------------------------------------------------------------------- the scrub's region ----

class Stop(Exception):
    pass


M32 = 0xffff_ffff


def signed(v):
    return v - (1 << 32) if v & (1 << 31) else v


def vadd(a, b):
    """a + b of two values: an int (mod 2^32), ('sp', offset from the entry sp), or None."""
    if isinstance(a, int) and isinstance(b, int):
        return (a + b) & M32
    if isinstance(a, tuple) and isinstance(b, int):
        return ('sp', a[1] + signed(b))
    if isinstance(b, tuple) and isinstance(a, int):
        return ('sp', b[1] + signed(a))
    return None


def vsub(a, b):
    if isinstance(a, int) and isinstance(b, int):
        return (a - b) & M32
    if isinstance(a, tuple) and isinstance(b, int):
        return ('sp', a[1] - signed(b))
    if isinstance(a, tuple) and isinstance(b, tuple):
        return (a[1] - b[1]) & M32
    return None


def arm_flags(a, b, sub):
    """NZCV of a + b or a - b, for ints; None when either is not one."""
    if not (isinstance(a, int) and isinstance(b, int)):
        return None
    if sub:
        r = (a - b) & M32
        c = a >= b
        v = ((a ^ b) & (a ^ r)) >> 31 & 1
    else:
        r = (a + b) & M32
        c = a + b > M32
        v = (~(a ^ b) & (a ^ r)) >> 31 & 1
    return {'n': r >> 31, 'z': int(r == 0), 'c': int(c), 'v': v}


def arm_cond(cond, fl):
    if cond in (None, 'al'):
        return True
    if fl is None:
        raise Stop(f'condition {cond} on flags the scrub computes from no constant')
    n, z, c, v = fl['n'], fl['z'], fl['c'], fl['v']
    return {'eq': z, 'ne': not z, 'cs': c, 'hs': c, 'cc': not c, 'lo': not c, 'mi': n,
            'pl': not n, 'vs': v, 'vc': not v, 'hi': c and not z, 'ls': not c or z,
            'ge': n == v, 'lt': n != v, 'gt': not z and n == v, 'le': z or n != v}[cond]


def scrub_written(name):
    """The bytes the scrub function stores below its entry sp, as offsets from it (negative), by
    running its code: it takes no input, so every value it computes is a constant or sp plus a
    constant, and every branch it takes is decided. (set, None), or (set so far, why) when an
    instruction or value is one this cannot follow; the set then counts for nothing."""
    f = funcs[name]
    insns = f['insns']
    at = {ins['addr']: i for i, ins in enumerate(insns)}
    regs = {'sp': ('sp', 0), 'zero': 0}
    written = set()
    fl = None
    it = []  # pending (condition) of a Thumb IT block
    i, steps = 0, 0
    rv = arch == 'riscv32'
    R = rv_reg if rv else arm_reg

    def val(tok):
        tok = tok.strip()
        if IMM_RE.match(tok) or NUM_RE.match(tok):
            return int(tok.lstrip('#'), 0) & M32
        r = R(tok)
        if r is None:
            raise Stop(f'operand {tok}')
        return regs.get(r)

    def store(addr, width):
        if isinstance(addr, tuple):
            for k in range(width):
                if addr[1] + k < 0:
                    written.add(addr[1] + k)

    def jump(tok):
        if not NUM_RE.match(tok.strip()) or int(tok, 0) not in at:
            raise Stop(f'branch target {tok}')
        return at[int(tok, 0)]

    try:
        while True:
            steps += 1
            if steps > 1_000_000 or i >= len(insns):
                raise Stop('no return within the step bound')
            ins = insns[i]
            mn, o = ins['mn'], split_ops(ins['ops'])
            nxt = i + 1
            if rv:
                b = mn[2:] if mn.startswith('c.') else mn
                if b == 'addi16sp':
                    b, o = 'addi', ['sp', 'sp', o[1]]
                elif b in ('addi4spn', 'lwsp', 'swsp'):
                    b = {'addi4spn': 'addi', 'lwsp': 'lw', 'swsp': 'sw'}[b]
                if b in ('addi', 'add', 'sub', 'mv', 'li', 'lui'):
                    if b == 'mv':
                        v = val(o[1])
                    elif b in ('li', 'lui'):
                        v = val(o[1]) if b == 'li' else (val(o[1]) << 12) & M32
                    elif b == 'sub':
                        v = vsub(val(o[1]), val(o[2]))
                    else:
                        v = vadd(val(o[1]), val(o[2]))
                    if R(o[0]) != 'zero':
                        regs[R(o[0])] = v
                elif b in RV_STORES or b in RV_LOADS:
                    base, off = rv_mem(o[1])
                    addr = vadd(regs.get(base), off & M32)
                    if b in RV_STORES:
                        store(addr, RV_STORES[b])
                    else:
                        regs[R(o[0])] = None
                elif b in ('beqz', 'bnez', 'beq', 'bne', 'bltu', 'bgeu', 'blt', 'bge'):
                    x = val(o[0])
                    y = 0 if b in ('beqz', 'bnez') else val(o[1])
                    if isinstance(x, tuple) and isinstance(y, tuple):
                        x, y = x[1], y[1]
                    elif not (isinstance(x, int) and isinstance(y, int)):
                        raise Stop(f'{mn} {ins["ops"]} on values the scrub computes from no constant')
                    elif b in ('blt', 'bge'):
                        x, y = signed(x), signed(y)
                    take = {'beqz': x == y, 'beq': x == y, 'bnez': x != y, 'bne': x != y,
                            'bltu': x < y, 'blt': x < y, 'bgeu': x >= y, 'bge': x >= y}[b]
                    if take:
                        nxt = jump(o[-1])
                elif b == 'j':
                    nxt = jump(o[0])
                elif b == 'ret':
                    return written, None
                elif b == 'nop':
                    pass
                else:
                    raise Stop(f'{mn} {ins["ops"]}')
            else:
                base_mn, _, cond = arm_base(mn)
                if re.match(r'^it[te]{0,3}$', base_mn):
                    first = o[0]
                    inv = {'eq': 'ne', 'ne': 'eq', 'cs': 'cc', 'hs': 'lo', 'cc': 'cs', 'lo': 'hs',
                           'mi': 'pl', 'pl': 'mi', 'vs': 'vc', 'vc': 'vs', 'hi': 'ls', 'ls': 'hi',
                           'ge': 'lt', 'lt': 'ge', 'gt': 'le', 'le': 'gt'}
                    it = [first] + [first if x == 't' else inv[first] for x in base_mn[2:]]
                    i = nxt
                    continue
                if it:
                    cond = it.pop(0)
                run = arm_cond(cond, fl)
                flag_set = base_mn.endswith('s') and base_mn[:-1] in ARM_FLAGGABLE
                b = base_mn[:-1] if flag_set else base_mn
                if not run:
                    pass
                elif b in ('push', 'pop'):
                    lst = arm_list(o[0])
                    if b == 'push':
                        regs['sp'] = vsub(regs['sp'], 4 * len(lst))
                        store(regs['sp'], 4 * len(lst))
                    else:
                        regs['sp'] = vadd(regs['sp'], 4 * len(lst))
                        for r in lst:
                            regs[r] = None
                        if 'pc' in lst:
                            return written, None
                elif b in ('mov', 'movw', 'mvn') and len(o) == 2:
                    v = val(o[1])
                    if b == 'mvn':
                        v = (~v) & M32 if isinstance(v, int) else None
                    regs[R(o[0])] = v
                    if flag_set:
                        fl = None if not isinstance(v, int) else \
                            dict(fl or {'c': None, 'v': None}, n=v >> 31, z=int(v == 0))
                elif b == 'movt':
                    lo = regs.get(R(o[0]))
                    regs[R(o[0])] = ((val(o[1]) << 16) | (lo & 0xffff)) \
                        if isinstance(lo, int) else None
                elif b in ('add', 'sub', 'addw', 'subw', 'cmp', 'cmn'):
                    if b in ('cmp', 'cmn'):
                        x, y = val(o[0]), val(o[1])
                    else:
                        rest = o[1:] if len(o) == 3 else o
                        x, y = val(rest[0]), val(rest[1])
                    sub = b in ('sub', 'subw', 'cmp')
                    v = vsub(x, y) if sub else vadd(x, y)
                    if b not in ('cmp', 'cmn'):
                        regs[R(o[0])] = v
                    if flag_set or b in ('cmp', 'cmn'):
                        fl = arm_flags(x, y, sub)
                elif b in ARM_STORES or b in ARM_LOADS:
                    mo = arm_mem_operand(o[1])
                    if mo is None or len(o) != 2 or mo[2] is not None:
                        raise Stop(f'{mn} {ins["ops"]}')
                    base, off, _, bang = mo
                    addr = vadd(regs.get(base), off & M32)
                    if b in ARM_STORES:
                        store(addr, ARM_STORES[b])
                    else:
                        regs[R(o[0])] = None
                    if bang:
                        regs[base] = addr
                elif b == 'b':
                    nxt = jump(o[0])
                elif b in ('cbz', 'cbnz'):
                    x = val(o[0])
                    if not isinstance(x, int):
                        raise Stop(f'{mn} {ins["ops"]} on a value the scrub computes from no constant')
                    if (x == 0) == (b == 'cbz'):
                        nxt = jump(o[1])
                elif b == 'bx' and R(o[0]) == 'lr':
                    return written, None
                elif b in ARM_NOPS:
                    pass
                else:
                    raise Stop(f'{mn} {ins["ops"]}')
            i = nxt
    except Stop as e:
        return written, str(e)


def contiguous(written):
    """The bytes from the entry sp down that the scrub writes without a gap."""
    d = 0
    while -(d + 1) in written:
        d += 1
    return d


def gaps(written, depth):
    """The unwritten byte ranges (depths below the entry sp) within the first `depth` bytes."""
    out, start = [], None
    for d in range(1, depth + 1):
        if -d not in written:
            start = d if start is None else start
        elif start is not None:
            out.append((start, d - 1))
            start = None
    if start is not None:
        out.append((start, depth))
    return out


scrub_lines = []
scrub_chain = set()
if scrub_name:
    sf = [n for n in funcs if n.split('.')[-1] == scrub_name]
    if not sf:
        gate_fail('scrub_short', f'scrub function {scrub_name} not found')
    for s in sf:
        # Any relocation: a call, or an address loaded and called through a register.
        users = [n for n, f in funcs.items() if s in f['refs']]
        if not users:
            gate_fail('scrub_short', f'scrub function {s} has no caller')
        scrub_chain.add(s)
        for u in users:
            reachable(u, scrub_chain)
            best, chain = 0, []
            for c in sorted(funcs[u]['callees'] - {s}):
                d, ch = deepest(c, [u])
                if d > best:
                    best, chain = d, ch
            written, why = scrub_written(s)
            covered = 0 if why else contiguous(written)
            need = best + scrub_margin
            scrub_lines.append(f'scrub: {short(u)} needs {best} + {scrub_margin} below its frame, '
                               f'{short(s)} writes {covered} without a gap below its entry sp '
                               f'(frame {funcs[s]["frame"]}): {fmt_chain(chain)}')
            if why:
                gate_fail('scrub_short', f'scrub {short(s)}: cannot follow its stores: {why}')
            elif need > covered:
                holes = ', '.join(f'{a}..{b}' for a, b in gaps(written, need)[:4])
                gate_fail('scrub_short', f'scrub too small under {u}: bytes {holes} below its '
                                         f'entry sp unwritten')

totals = dict(gate_counts)
for n, f in funcs.items():
    for k, v in f['counts'].items():
        if k in GATED_KINDS and core_prefix is not None and not is_core(n):
            continue
        totals[k] = totals.get(k, 0) + v

roots = sorted(funcs)
gated_set = [n for n in roots if core_prefix is None or is_core(n)]
deep_name = max(gated_set, key=lambda n: deepest(n, [])[0]) if gated_set else None
deep = deepest(deep_name, []) if deep_name else (0, [])
largest = max((funcs[n]['frame'] for n in gated_set), default=0)
checked = [n for n in roots if n in scrub_chain or n in gated_set]
unparsed_sp = [f'{short(n)}: {u}' for n in checked for u in funcs[n]['unparsed']]
unparsed_insn = [f'{short(n)}: {u}' for n in checked for u in funcs[n]['errs']]

kinds = ['conditional_branches', 'it_blocks', 'indirect_jumps', 'helper_calls', 'indexed_memory',
         'pointer_as_data']
if core_prefix is not None:
    kinds += ['foreign_refs', 'inlined_core', 'missing_entries', 'callers_not_calling']
if scrub_name:
    kinds += ['scrub_short']
print(' '.join(f'{k}={totals.get(k, 0)}' for k in kinds)
      + f' deepest_stack={deep[0]} largest_frame={largest}')
print('  deepest chain: ' + fmt_chain(deep[1]))
for line in scrub_lines:
    print('  ' + line)
for n in roots:
    shown = {k: v for k, v in funcs[n]['counts'].items()
             if v and (core_prefix is None or is_core(n) or k not in GATED_KINDS)}
    if shown:
        print(f'  {short(n)}: ' + ' '.join(f'{k}={v}' for k, v in sorted(shown.items())))
        for w in funcs[n].get('where', [])[:4]:
            print(f'    {w}')
for p in sorted(set(problems)):
    print('  ' + short(p))
for r in recursive:
    print('  recursive: ' + short(r))
for u in unparsed_sp:
    print('  unparsed stack adjustment: ' + u)
for u in unparsed_insn[:12]:
    print('  unparsed instruction: ' + u)
if len(unparsed_insn) > 12:
    print(f'  unparsed instruction: {len(unparsed_insn) - 12} more')
for e in listing_errors[:8]:
    print('  unparsed listing: ' + e)
reasons = [k for k in kinds if totals.get(k, 0)] + (['recursive'] if recursive else []) \
    + (['unparsed'] if unparsed_sp or unparsed_insn or listing_errors else [])
print('  reasons: ' + (','.join(reasons) if reasons else 'none'))
sys.exit(1 if reasons else 0)
