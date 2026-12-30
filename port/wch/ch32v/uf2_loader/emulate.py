#!/usr/bin/env python3
"""Run the linked UF2 loader and its updater against a model of the chip and of a USB host.

    pip install unicorn
    emulate.py loader.elf [--updater update.uf2 --standin standin.elf --symbols symbols.elf]
               [--file image.uf2] [test ...]

`zig build emulate` in port/wch/ch32v runs it with the files it builds. With --file it uploads
that file as well, and checks that it starts. The update tests need --updater and --standin, a
loader built to stand in for an older one; test_loader_fill needs --symbols, the loader linked
with its symbols kept.

The model covers what the loader and the updater touch: flash with its erase and program
sequence, key sequence, busy flags and write protection, the software reset, the independent
watchdog, backup registers, reset flags, SysTick, the supply voltage detector and the USBD
peripheral with its data toggles. The host enumerates the loader and talks bulk-only mass storage to it. It does
not model timing on the bus or flash wait states; those need the board.
"""
import ctypes
import random
import struct
import sys

from unicorn import UC_ARCH_RISCV, UC_HOOK_BLOCK, UC_HOOK_MEM_WRITE, UC_MODE_RISCV32, UC_PROT_ALL, Uc, UcError
from unicorn.riscv_const import UC_RISCV_REG_MTVEC, UC_RISCV_REG_PC

FLASH_SIZE = 224 * 1024
FLASH = 0x08000000
IMAGE = 0x2000
RESUME = 0x2100  # update_resume
ERASED = struct.pack("<I", 0xE339E339)
PAGE = 256
LOADER_PAGES = IMAGE // PAGE
RECORD = 0x1FE0
MAGIC_LOADER, MAGIC_IMAGE, MAGIC_NEW = 0x624C, 0x4170, 0x7055
PIN, POR, SFT, IWDG, WWDG = (1 << n for n in (26, 27, 28, 29, 30))
ACK, NAK, STALL, OFF = 3, 2, 1, 0
KEY1, KEY2 = 0x45670123, 0xCDEF89AB
BSY, WRBSY, WRPRTERR, EOP = 1, 1 << 1, 1 << 4, 1 << 5
# Self-jumps the compiler and the assembler write for a wait that never ends.
SPIN = (b"\x01\xa0", b"\x6f\x00\x00\x00")


class Stall(Exception):
    pass


class Timeout(Exception):
    pass


class Chip:
    def __init__(self, loader):
        self.flash = ctypes.create_string_buffer(ERASED * (FLASH_SIZE // 4), FLASH_SIZE)
        self.loader = loader
        ctypes.memmove(self.flash, loader, len(loader))
        self.bkp = {}
        self.flags = 0
        self.lsi_works = True
        self.break_program = None  # page offset whose programming goes wrong
        # Option bytes and signature: the values of a QT Py CH32V203 without protection.
        self.obr = 1 << 2  # IWDG_SW: the IWDG starts only in software
        self.wpr = 0xFFFFFFFF
        self.flash_kib = 32
        self.chip_id = 0x20360510
        # Busy time of each flash operation in µs, and the supply detector output, as functions.
        # An operation keeps the controller busy for launch_us before BSY shows (RM §32.5.6),
        # then for busy_us with BSY set; EOP follows. Each word written to the program buffer
        # sets WRBSY for wrbsy_us(page, word).
        self.busy_us = lambda op: 0
        self.launch_us = lambda op: 0
        self.wrbsy_us = lambda page, word: 0
        # Busy times from the moment the loader detaches before its reset: dict(bsy=µs, wrbsy=µs).
        self.detach_busy = None
        self.detached_at = None  # (clock_us, FLASH_STATR reads so far) at the loader's detach
        # A software reset while the controller is busy fails the test, unless this is set.
        self.allow_busy_reset = False
        self.busy_resets = []  # clock_us of each software reset with the controller busy
        self.statr_reads = 0  # FLASH_STATR reads since the first power-on
        self.sft_resets = []  # each software reset: dict(at=clock_us, reads=statr_reads, last_tick=tick_reads)
        self.tick_reads = None  # (clock_us, statr_reads) at the last SysTick read
        # An exception right after the launch of each operation for which this returns true.
        self.trap_on = lambda op: False
        self.pending_trap = False
        self.pvdo = lambda chip: 0
        self.pvd_reads = []  # (µs since PVDE was set, operations so far, PVDO, resets so far)
        self.ops = []  # every erase STRT and program PGSTRT: dict(kind, page, at, data)
        # A cut: dict(after=n, how="power" or "pin", tear=None, "first" or "second"). Operation n
        # is the n-th of `ops`; 0 cuts in the updater's check, at its first FLASH_OBR read.
        self.cut = None
        self.torn = set()
        self.clock_us = 0  # time since the first power-on, across resets
        self.run_image = False  # the image is the updater: run past the image entry
        self.page0_names = None  # name: content of page 0 that a reset may find
        self.boot0 = None  # set when a reset finds a page 0 only BOOT0 recovers
        self.resets = []
        self.reset_times = []  # clock_us of each reset
        self.power_on()

    # Resets

    def power_on(self):
        self.bkp = {}
        self.flags = 0
        self.reset(POR | PIN)

    def reset(self, flag):
        self.resets.append(flag)
        self.reset_times.append(self.clock_us)
        self.flags |= flag
        self.now_us = 0
        self.ticks = 0
        self.regs = {}
        self.iwdg = dict(on=False, unlocked=False, psc=0, rlr=0xFFF, fed=0)
        self.lsion = False
        # A reset ends the operation in progress; buffered words never reach the page.
        if getattr(self, "buffer", None):
            self.restore(self.buffer_page, self.buffer_before)
        self.buffer, self.buffer_page, self.buffer_before = {}, None, None
        self.locked = self.fast_locked = True
        self.keys = self.fast_keys = 0  # key words written in a row
        self.busy_until = self.visible_at = self.wrbsy_until = 0
        self.eop_pending = False
        self.statr = 0
        self.pvde_at = None
        self.image_running = False
        self.waiting = False  # in a wait without a watchdog
        self.epr = [0] * 8
        self.istr = 0
        self.cntr = 3
        self.daddr = 0
        self.pma = [0] * 256
        self.attached = False
        self.pending_reset = None
        self.pending_trap = False
        self.pc = 0
        self.speed = 40  # SysTick ticks per read
        uc = self.uc = Uc(UC_ARCH_RISCV, UC_MODE_RISCV32)
        uc.mem_map_ptr(0, FLASH_SIZE, UC_PROT_ALL, ctypes.addressof(self.flash))
        uc.mem_map_ptr(FLASH, FLASH_SIZE, UC_PROT_ALL, ctypes.addressof(self.flash))
        uc.mem_map(0x20000000, 12 * 1024)
        self.sram_fill = bytes(random.Random(1).randbytes(10 * 1024))
        uc.mem_write(0x20000000, self.sram_fill)
        uc.mem_map(0x1FFFF000, 0x1000)
        uc.mem_write(0x1FFFF704, struct.pack("<I", self.chip_id))
        uc.mem_write(0x1FFFF7E0, struct.pack("<H", self.flash_kib))
        uc.mem_write(0x1FFFF7E8, bytes(range(0x10, 0x1C)))
        for base in (0x40000000, 0x40010000, 0x40020000, 0xE0000000):
            uc.mmio_map(base, 0x10000, self.read, base, self.write, base)
        uc.hook_add(UC_HOOK_MEM_WRITE, self.flash_write, begin=0, end=FLASH_SIZE - 1)
        uc.hook_add(UC_HOOK_MEM_WRITE, self.flash_write, begin=FLASH, end=FLASH + FLASH_SIZE - 1)
        # The image's entries: the loader jumps to the first, the page-0 stub to the second.
        for entry in (IMAGE, RESUME):
            uc.hook_add(UC_HOOK_BLOCK, self.image_entered, begin=entry, end=entry)
        if self.page0_names is not None and self.boot0 is None:
            state = self.page0_state()
            if state not in self.page0_names:
                self.boot0 = state

    def image_entered(self, uc, address, size, data):
        self.image_running = True

    def page0_state(self):
        """Names what page 0 holds, from `page0_names` or as one of the BOOT0-only states."""
        if 0 in self.torn:
            return "page 0 torn"
        page = self.flash.raw[:PAGE]
        for name, content in self.page0_names.items():
            if page == content:
                return name
        return "page 0 erased" if page == ERASED * (PAGE // 4) else "page 0 does not verify"

    # Time

    def advance(self):
        if self.regs.get(0xE000F000, 0) & 1:
            self.ticks += self.speed
        fast = self.regs.get(0x40021004, 0) & 3 == 2
        step = self.speed / (12 if fast else 1)
        self.now_us += step
        self.clock_us += step
        w = self.iwdg
        if w["on"] and self.now_us - w["fed"] > self.iwdg_timeout_us():
            self.pending_reset = IWDG
            self.uc.emu_stop()

    def iwdg_timeout_us(self):
        w = self.iwdg
        return (w["rlr"] + 1) * (4 << min(w["psc"], 6)) * 1e6 / 40000

    def busy(self):
        """An operation runs, whether BSY shows yet or not."""
        return self.clock_us < self.busy_until

    def write_busy(self):
        return self.clock_us < self.wrbsy_until

    # Registers

    def read(self, uc, offset, size, base):
        a = base + offset
        if a == 0xE000F008:
            self.advance()
            self.tick_reads = (self.clock_us, self.statr_reads)
            return self.ticks & 0xFFFFFFFF
        if 0x40006000 <= a < 0x40006400:
            assert a % 4 == 0 or size < 4
            return self.pma[(a - 0x40006000) // 4] if a % 4 < 2 else 0
        if 0x40005C00 <= a < 0x40005C20:
            return self.epr[(a - 0x40005C00) // 4]
        if a == 0x40005C40:
            return self.cntr
        if a == 0x40005C44:
            for i, e in enumerate(self.epr):
                if e & 0x8080:
                    return self.istr | 0x8000 | i
            return self.istr
        if a == 0x40005C4C:
            return self.daddr
        if 0x40006C04 <= a <= 0x40006C28:
            return self.bkp.get((a - 0x40006C00) // 4, 0) if self.regs.get(0x4002101C, 0) >> 27 & 1 else 0
        if a == 0x40021024:
            return self.flags | self.lsion | (self.lsion and self.lsi_works) << 1
        if a == 0x40021000:
            v = self.regs.get(a, 0x83)
            return v | (v >> 24 & 1) << 25
        if a == 0x40021004:
            v = self.regs.get(a, 0)
            return v & ~0xC | (v & 3) << 2
        if a == 0x40003004:
            return self.iwdg["psc"]
        if a == 0x40003008:
            return self.iwdg["rlr"]
        if a == 0x4000300C:
            return 0
        if a == 0x4002200C:
            self.advance()
            self.statr_reads += 1
            if self.eop_pending and not self.busy():
                self.statr |= EOP
                self.eop_pending = False
            value = self.statr
            if self.visible_at <= self.clock_us < self.busy_until:
                value |= BSY
            if self.write_busy():
                value |= WRBSY
            return value
        if a == 0x40022010:
            return self.regs.get(a, 0) & ~0x8080 | self.locked << 7 | self.fast_locked << 15
        if a == 0x4002201C:
            if self.cut and self.cut["after"] == 0 and self.image_running and self.run_image:
                self.cut_now()
            return self.obr
        if a == 0x40022020:
            return self.wpr
        if a == 0x40007004:
            assert self.pvde_at is not None, "PVDO read with the detector off (RM §2.4.2)"
            value = self.pvdo(self)
            self.pvd_reads.append((self.clock_us - self.pvde_at, len(self.ops), value, len(self.resets)))
            return value << 2
        return self.regs.get(a, 0)

    def write(self, uc, offset, size, v, base):
        a = base + offset
        if a == 0x40003000:
            w = self.iwdg
            assert size == 2
            if v == 0x5555:
                w["unlocked"] = True
            elif v == 0xAAAA:
                w["fed"], w["unlocked"] = self.now_us, False
            elif v == 0xCCCC:
                w["on"], w["fed"], w["unlocked"] = True, self.now_us, False
        elif a in (0x40003004, 0x40003008):
            assert self.iwdg["unlocked"] and self.lsion
            self.iwdg["psc" if a == 0x40003004 else "rlr"] = v
        elif 0x40006000 <= a < 0x40006400:
            assert a % 4 == 0, "packet memory takes the low halfword"
            self.pma[(a - 0x40006000) // 4] = v & 0xFFFF
        elif 0x40005C00 <= a < 0x40005C20:
            i = (a - 0x40005C00) // 4
            old = self.epr[i]
            self.epr[i] = (old & v & 0x8080) | ((old ^ v) & 0x7070) | (v & 0x070F) | (old & 0x0800)
        elif a == 0x40005C40:
            self.cntr = v
        elif a == 0x40005C44:
            self.istr &= v
        elif a == 0x40005C4C:
            self.daddr = v
        elif 0x40006C04 <= a <= 0x40006C28:
            assert self.regs.get(0x40007000, 0) >> 8 & 1 and self.regs.get(0x4002101C, 0) >> 27 & 3 == 3
            self.bkp[(a - 0x40006C00) // 4] = v & 0xFFFF
        elif a == 0x40021024:
            self.lsion = bool(v & 1)
            if v >> 24 & 1:
                self.flags = 0
        elif a == 0x40023800:
            if self.attached and not v & 2 and self.detach_busy:
                self.detached_at = (self.clock_us, self.statr_reads)
                self.visible_at = self.clock_us
                self.busy_until = self.clock_us + self.detach_busy.get("bsy", 0)
                self.wrbsy_until = self.clock_us + self.detach_busy.get("wrbsy", 0)
            self.regs[a] = v
            self.attached = bool(v & 2)
        elif 0x40022000 <= a < 0x40022030:
            self.flash_register(a, v)
        elif a == 0x40007000:
            if v & 1 << 4 and self.pvde_at is None:
                self.pvde_at = self.clock_us
            elif not v & 1 << 4:
                self.pvde_at = None
            self.regs[a] = v
        elif a == 0xE000F008:
            self.ticks = v
        elif a == 0xE000E048 and v == 0xBEEF0080:
            if self.busy() or self.write_busy():
                self.busy_resets.append(self.clock_us)
                assert self.allow_busy_reset, "software reset while the flash controller is busy"
            self.sft_resets.append(dict(at=self.clock_us, reads=self.statr_reads, last_tick=self.tick_reads))
            self.pending_reset = SFT
            uc.emu_stop()
        else:
            self.regs[a] = v

    # Flash

    def flash_register(self, a, v):
        """FLASH_KEYR to FLASH_MODEKEYR, RM §32.4 and the sequences of §32.5."""
        assert not self.busy() and not self.write_busy(), \
            f"flash register {a:#x} written while the controller is busy (RM §32.5.3 note)"
        if a == 0x40022004:
            # KEY1 then KEY2, with nothing between; anything else locks until reset (RM §32.5.2).
            assert self.locked, "KEYR written while unlocked"
            assert (self.keys, v) in ((0, KEY1), (1, KEY2)), "wrong KEYR sequence: locked until reset"
            self.keys += 1
            self.locked = self.keys < 2
            if not self.locked:
                self.keys = 0
            return
        assert self.keys == 0, "a write between KEY1 and KEY2"
        if a == 0x40022024:
            assert not self.locked and self.fast_locked, "MODEKEYR before KEYR, or while unlocked"
            assert (self.fast_keys, v) in ((0, KEY1), (1, KEY2)), "wrong MODEKEYR sequence"
            self.fast_keys += 1
            self.fast_locked = self.fast_keys < 2
            if not self.fast_locked:
                self.fast_keys = 0
            return
        assert self.fast_keys == 0, "a write between the MODEKEYR keys"
        if a == 0x4002200C:
            self.statr &= ~(v & (EOP | WRPRTERR))
            return
        if a != 0x40022010:
            self.regs[a] = v
            return
        self.regs[a] = v
        if v & 0x8080:
            self.locked, self.fast_locked = self.locked or bool(v & 0x80), self.fast_locked or bool(v & 0x8000)
            return
        assert not self.locked and not self.fast_locked, "CTLR written while locked"
        if v >> 17 & 1 and v >> 6 & 1:
            page = self.regs[0x40022014] - FLASH
            assert page % PAGE == 0 and 0 <= page < FLASH_SIZE, hex(page)
            self.operation("erase", page, ERASED * (PAGE // 4))
        if v >> 16 & 1 and v >> 21 & 1:
            assert len(self.buffer) == PAGE // 4, "fast programming takes 64 words (RM §32.5.6)"
            page = self.buffer_page
            after = self.flash.raw[page:page + PAGE]
            self.restore(page, self.buffer_before)
            self.buffer, self.buffer_page = {}, None
            if self.break_program == page:
                after = bytes(4) + after[4:]
            self.operation("program", page, after)

    def restore(self, page, content):
        ctypes.memmove(ctypes.addressof(self.flash) + page, content, PAGE)

    def updating(self):
        return self.run_image and self.image_running

    def protected(self, page):
        # RDPRT covers the first 4 KiB (RM §32.2.2); WRP bit n 4 KiB from n × 4 KiB (RM §32.4.7).
        # The RM does not say which bit covers flash past 128 KiB: the model lets bit 31 do it.
        return (self.obr & 2 and page < 4096) or not self.wpr >> min(page // 4096, 31) & 1

    def operation(self, kind, page, after):
        """One erase or program: write protection, the cut, the busy time."""
        if self.updating():
            assert page < IMAGE or page == IMAGE, f"the updater wrote page {page:#x}"
        else:
            assert page >= IMAGE, f"the loader wrote its own page {page:#x}"
        op = dict(kind=kind, page=page, at=self.clock_us, data=after if kind == "program" else None,
                  resumes=self.bkp.get(8, 0), reads=self.statr_reads)
        self.ops.append(op)
        self.visible_at = self.clock_us + self.launch_us(op)
        self.busy_until = self.visible_at + self.busy_us(op)
        self.eop_pending = True
        if self.trap_on(op):
            self.pending_trap = True
            self.uc.emu_stop()
        cut = self.cut if self.cut and self.cut["after"] == len(self.ops) else None
        if self.protected(page):
            self.statr |= WRPRTERR
            if cut:
                self.cut_now()
            return
        before = self.flash.raw[page:page + PAGE]
        if cut and cut["tear"]:
            half = PAGE // 2
            after = after[:half] + before[half:] if cut["tear"] == "first" else before[:half] + after[half:]
            self.torn.add(page // PAGE)
        else:
            self.torn.discard(page // PAGE)
        self.restore(page, after)
        if cut:
            self.cut_now()

    def cut_now(self):
        self.pending_reset = "cut"
        self.uc.emu_stop()

    def flash_write(self, uc, access, address, size, value, data):
        offset = address & 0xFFFFFF
        assert size == 4
        assert not self.busy() and not self.write_busy(), "flash data written while the controller is busy"
        assert self.regs.get(0x40022010) == 1 << 16 and not self.fast_locked
        assert self.flash.raw[offset:offset + 4] == ERASED, "programming a word that is not erased"
        page = offset & -PAGE
        if self.buffer_page is None:
            self.buffer_page, self.buffer_before = page, self.flash.raw[page:page + PAGE]
        assert page == self.buffer_page, "fast programming stays in one page"
        self.buffer[offset] = value
        self.wrbsy_until = self.clock_us + self.wrbsy_us(page, (offset - page) // 4)

    # Execution

    def step(self, instructions=400):
        """Runs a slice. Returns False once the image has started, unless it is the updater."""
        if self.image_running and not self.run_image:
            return False
        if self.boot0 is not None:
            return True
        self.uc.emu_start(self.pc, 0xFFFFFFFC if self.run_image else IMAGE, count=instructions)
        self.pc = self.uc.reg_read(UC_RISCV_REG_PC)
        if self.pending_trap and not self.pending_reset:
            # Where an exception leads: the trap vector, with interrupts off.
            self.pending_trap = False
            self.pc = self.uc.reg_read(UC_RISCV_REG_MTVEC) & ~0x3FF
        elif self.pending_reset == "cut":
            how, self.cut = self.cut["how"], None
            if how == "power":
                self.power_on()
            else:
                self.reset(PIN)
        elif self.pending_reset:
            self.reset(self.pending_reset)
        elif self.pc == IMAGE and not self.run_image:
            self.image_running = True
            return False
        elif self.run_image and bytes(self.uc.mem_read(self.pc, 4)).startswith(SPIN):
            # A wait that only a watchdog reset ends: skip to that reset.
            if self.iwdg["on"]:
                skip = self.iwdg_timeout_us() - (self.now_us - self.iwdg["fed"]) + 1
                self.now_us += skip
                self.clock_us += skip
                self.reset(IWDG)
            else:
                self.waiting = True
        return True

    def boot(self):
        """Runs until the image starts or the loader attaches."""
        for _ in range(200000):
            if not self.step():
                return "image"
            if self.attached:
                return "loader"
        raise Timeout("boot")

    def image_flash(self):
        return self.flash.raw[IMAGE:]

    def blank(self):
        return self.flash.raw[IMAGE:IMAGE + 4] == ERASED


class Host:
    def __init__(self, chip):
        self.chip = chip
        self.toggle = {}
        self.tag = 0

    def wait(self, ready, what):
        for _ in range(4000):
            if ready():
                return
            if not self.chip.step():
                raise Timeout(what + ": image started")
            if not self.chip.attached:
                raise Timeout(what + ": detached")
        raise Timeout(what)

    def stat(self, ep, tx):
        return self.chip.epr[ep] >> (4 if tx else 12) & 3

    def buffer(self, ep, tx):
        return self.chip.pma[ep * 4 + (0 if tx else 2)] // 2

    def bus_reset(self):
        self.chip.epr = [0] * 8
        self.chip.daddr = 0
        self.chip.istr |= 1 << 10
        self.toggle = {}
        self.wait(lambda: not self.chip.istr & 1 << 10, "bus reset")
        self.chip.step()

    def setup(self, data):
        c = self.chip
        # The hardware refuses a SETUP only while the last packet it received is pending.
        self.wait(lambda: not c.epr[0] & 0x8000, "setup")
        start = self.buffer(0, False)
        c.pma[start:start + 4] = struct.unpack("<4H", data)
        c.pma[3] = c.pma[3] & 0xFC00 | 8
        c.epr[0] = c.epr[0] & 0x078F | 0x8000 | 0x0800 | 0x4040 | NAK << 12 | NAK << 4

    def packet_in(self, ep):
        c = self.chip
        self.wait(lambda: self.stat(ep, True) not in (NAK, OFF) and not c.epr[ep] & 0x80, f"in {ep}")
        if self.stat(ep, True) == STALL:
            raise Stall(ep)
        n = c.pma[ep * 4 + 1] & 0x3FF
        start = self.buffer(ep, True)
        raw = struct.pack(f"<{(n + 1) // 2}H", *c.pma[start:start + (n + 1) // 2])[:n]
        assert c.epr[ep] >> 6 & 1 == self.toggle.get((ep, "in"), 0 if ep else 1), f"data toggle, ep {ep} in"
        self.toggle[ep, "in"] = self.toggle.get((ep, "in"), 0 if ep else 1) ^ 1
        c.epr[ep] = (c.epr[ep] ^ 0x40) & ~0x30 | NAK << 4 | 0x80
        return raw

    def packet_out(self, ep, data):
        c = self.chip
        self.wait(lambda: self.stat(ep, False) not in (NAK, OFF) and not c.epr[ep] & 0x8000, f"out {ep}")
        if self.stat(ep, False) == STALL:
            raise Stall(ep)
        assert c.epr[ep] >> 14 & 1 == self.toggle.get((ep, "out"), 0 if ep else 1), f"data toggle, ep {ep} out"
        self.toggle[ep, "out"] = self.toggle.get((ep, "out"), 0 if ep else 1) ^ 1
        if data:
            start = self.buffer(ep, False)
            padded = data + b"\0" * (len(data) % 2)
            c.pma[start:start + len(padded) // 2] = struct.unpack(f"<{len(padded) // 2}H", padded)
        c.pma[ep * 4 + 3] = c.pma[ep * 4 + 3] & 0xFC00 | len(data)
        c.epr[ep] = (c.epr[ep] ^ 0x4000) & ~0x3800 | NAK << 12 | 0x8000

    def control(self, kind, request, value=0, index=0, length=0, settle=True):
        self.toggle.pop((0, "in"), None)
        self.toggle.pop((0, "out"), None)
        self.setup(struct.pack("<BBHHH", kind, request, value, index, length))
        if not length:
            assert self.packet_in(0) == b""
            if settle:
                self.wait(lambda: not self.chip.epr[0] & 0x80, "status")
            return b""
        out = b""
        while len(out) < length:
            p = self.packet_in(0)
            out += p
            if len(p) < 8:
                break
        self.packet_out(0, b"")
        return out

    def enumerate(self):
        self.bus_reset()
        assert self.control(0x80, 6, 0x100, 0, 64)[:4] == b"\x12\x01\x00\x02"
        self.control(0, 5, 7)
        assert self.chip.daddr == 0x87
        assert len(self.control(0x80, 6, 0x100, 0, 18)) == 18
        assert len(self.control(0x80, 6, 0x200, 0, 9)) == 9
        configuration = self.control(0x80, 6, 0x200, 0, 0xFFFF)
        assert len(configuration) == 32 and configuration[8] * 2 <= 100
        strings = [self.control(0x80, 6, 0x300 | i, 0x409, 255) for i in range(4)]
        for s in strings:
            assert s[0] == len(s) and s[1] == 3, s
        self.names = [s[2:].decode("utf-16-le") for s in strings[1:]]
        assert self.names[1] == "QT Py CH32V203 Boot" and len(self.names[2]) == 24
        self.control(0, 9, 1)
        self.toggle.pop((1, "in"), None)
        self.toggle.pop((1, "out"), None)
        assert self.control(0xA1, 0xFE, 0, 0, 1) == b"\0"

    def clear_halt(self, ep):
        self.control(2, 1, 0, ep)
        self.toggle[1, "in" if ep & 0x80 else "out"] = 0

    def command(self, cdb, length=0, data=None):
        """Bulk-only transport as in USB MSC BOT 1.0 §6.7. Returns (status, data)."""
        self.tag += 1
        flags = 0 if data is not None else 0x80
        self.packet_out(1, struct.pack("<IIIBBB16s", 0x43425355, self.tag, length, flags, 0, len(cdb), cdb))
        got = b""
        try:
            if data is not None:
                for i in range(0, len(data), 64):
                    self.packet_out(1, data[i:i + 64])
            else:
                while len(got) < length:
                    p = self.packet_in(1)
                    got += p
                    if len(p) < 64:
                        break
        except Stall:
            expect("halted", self.control(0x82, 0, 0, 0x81, 2), b"\1\0")
            self.clear_halt(1 if data is not None else 0x81)
            expect("halt cleared", self.control(0x82, 0, 0, 0x81, 2), b"\0\0")
        try:
            csw = self.packet_in(1)
        except Stall:
            self.clear_halt(0x81)
            csw = self.packet_in(1)
        signature, tag, residue, status = struct.unpack("<IIIB", csw)
        if data is None or status == 0:
            assert residue == (length - len(got) if data is None else 0), f"residue {residue}"
        assert signature == 0x53425355 and tag == self.tag, csw
        return status, got

    def write(self, lba, data):
        n = len(data) // 512
        return self.command(struct.pack(">BBIBHB", 0x2A, 0, lba, 0, n, 0), len(data), data)[0]

    def read(self, lba, n):
        status, data = self.command(struct.pack(">BBIBHB", 0x28, 0, lba, 0, n, 0), n * 512)
        assert status == 0
        return data

    def sense(self):
        _, s = self.command(b"\x03\0\0\0\x12\0", 18)
        return s[2] & 15, s[12] if s[7] >= 5 else None  # SPC-4 §4.5.3: byte 7 counts the bytes after it


def uf2(image, base=IMAGE, family=0x699B62EC):
    pages = [image[i:i + PAGE].ljust(PAGE, b"\0") for i in range(0, len(image), PAGE)]
    return [
        struct.pack("<8I476sI", 0x0A324655, 0x9E5D5157, 0x2000, base + i * PAGE, PAGE, i, len(pages), family,
                    p, 0x0AB16F30) for i, p in enumerate(pages)
    ]


def image(seed, size):
    return random.Random(seed).randbytes(size)


def expect(what, got, want):
    assert got == want, f"{what}: got {got!r}, expected {want!r}"


def new_board(loader, with_image=None):
    chip = Chip(loader)
    if with_image:
        ctypes.memmove(ctypes.addressof(chip.flash) + IMAGE, with_image, len(with_image))
    return chip


def in_loader(chip):
    expect("boot", chip.boot(), "loader")
    host = Host(chip)
    host.enumerate()
    return host


def run_to_image(chip, limit=200000):
    for _ in range(limit):
        if not chip.step():
            return
    raise Timeout("image start")


def image_resets(chip, flag, request=None, heard=False):
    """The image sets its registers and resets. Returns where the board ends up."""
    if request is not None:
        chip.bkp[10] = request
    if heard:
        chip.bkp[9] = 0
    chip.reset(flag)
    return chip.boot()


# Tests


def test_upload(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    expect("capacity", host.command(b"\x25" + bytes(9), 8), (0, struct.pack(">II", 0x3FFF, 512)))
    boot = host.read(0, 1)
    expect("boot signature", boot[510:], b"\x55\xaa")
    assert b"QT Py CH32V203" in host.read(66, 1)
    expect("root entries", host.read(65, 1)[0:11], b"QTPY203BOOT")
    img = image(1, 30876)
    blocks = uf2(img)
    expect("FAT write", host.write(1, bytes(1024)), 0)
    for i in range(0, len(blocks), 8):
        assert chip.blank()
        expect("write", host.write(100 + i, b"".join(blocks[i:i + 8])), 0)
    run_to_image(chip)
    expect("flash", chip.image_flash()[:len(img)], img)
    expect("starts", chip.bkp[9], 1)
    expect("request", chip.bkp[10], 0)
    expect("flags", chip.flags, 0)
    assert chip.iwdg["on"] and chip.iwdg["psc"] == 6 and chip.iwdg["rlr"] == 0xFFF
    expect("loader untouched", chip.flash.raw[:len(loader)], loader)


def test_largest_image(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    img = image(2, FLASH_SIZE - IMAGE)
    data = b"".join(uf2(img))
    for i in range(0, len(data), 65536):
        expect("write", host.write(100 + i // 512, data[i:i + 65536]), 0)
    run_to_image(chip)
    assert chip.image_flash() == img


def test_interrupted_upload(loader):
    old = image(3, 5000)
    for loss in ("power", "watchdog"):
        chip = new_board(loader, old)
        chip.bkp[10] = MAGIC_LOADER
        host = in_loader(chip)
        for b in uf2(image(4, 9000))[:20]:
            expect("write", host.write(100, b), 0)
        if loss == "power":
            chip.power_on()
        else:
            chip.reset(IWDG)
        host = in_loader(chip)
        img = image(4, 9000)
        for b in uf2(img):
            expect("write", host.write(100, b), 0)
        run_to_image(chip)
        expect("flash", chip.image_flash()[:len(img)], img)


def test_new_copy_after_broken_one(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    v1 = image(5, 40 * PAGE)
    v2 = v1[:10 * PAGE] + image(6, 30 * PAGE)
    for b in uf2(v1)[:25]:
        expect("write", host.write(100, b), 0)
    host.enumerate()
    for b in uf2(v2):
        expect("write", host.write(100, b), 0)
    run_to_image(chip)
    expect("flash", chip.image_flash()[:len(v2)] == v2, True)


def test_any_order(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    img = image(7, 50 * PAGE)
    blocks = uf2(img)
    random.Random(8).shuffle(blocks)
    for b in blocks:
        expect("write", host.write(100, b), 0)
    run_to_image(chip)
    expect("flash", chip.image_flash()[:len(img)] == img, True)


def test_wrong_files(loader):
    old = image(9, 3000)
    chip = new_board(loader, old)
    chip.bkp[10] = MAGIC_LOADER
    host = in_loader(chip)
    expect("other family", host.write(100, b"".join(uf2(image(10, 2000), family=0xE48BFF56))), 0)
    expect("old image kept", chip.image_flash()[:3000], old)
    expect("linked at 0", host.write(100, b"".join(uf2(image(10, 20000), base=0))), 1)
    expect("sense", host.sense(), (3, 0x0C))
    expect("old image still kept", chip.image_flash()[:3000], old)
    assert not chip.image_running
    img = image(11, 6000)
    expect("then the right file", host.write(100, b"".join(uf2(img))), 0)
    run_to_image(chip)
    expect("flash", chip.image_flash()[:6000], img)


def test_flash_failure(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    blocks = uf2(image(12, 10 * PAGE))
    chip.break_program = IMAGE + 3 * PAGE
    expect("bad page", host.write(100, b"".join(blocks[:4])), 1)
    chip.break_program = None
    expect("the rest", host.write(104, b"".join(blocks[3:9])), 0)
    chip.break_program = IMAGE
    expect("bad first page", host.write(110, blocks[9]), 1)
    assert chip.blank()
    chip.reset(SFT)
    expect("boot", chip.boot(), "loader")


def test_unsupported_commands(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    for _ in range(3):
        expect("inquiry page", host.command(b"\x12\x01\x80\0\xff\0", 255)[0], 1)
        expect("sense", host.sense(), (5, 0x24))
        expect("read TOC", host.command(b"\x43" + bytes(9), 12)[0], 1)
        expect("prevent removal", host.command(b"\x1e\0\0\0\x01\0")[0], 1)
        expect("write past the end", host.write(0x4000, bytes(512)), 1)
        expect("ready", host.command(bytes(6))[0], 0)
        expect("inquiry", len(host.command(b"\x12\0\0\0\x24\0", 36)[1]), 36)
    read = struct.pack(">BBIBHB", 0x28, 0, 0, 0, 1, 0)
    for length in (0, 64, 1024):
        expect("read of another length", host.command(read, length), (1, b""))
        expect("sense", host.sense(), (5, 0x24))
    mode = host.command(b"\x5a\0\x3f\0\0\0\0\0\x40\0", 64)[1]
    expect("mode sense length", struct.unpack(">H", mode[:2])[0], len(mode) - 2)
    # BOT §6.7.2: never more than the host asked for
    for cdb, full in ((b"\x12\0\0\0%c\0", 36), (b"\x03\0\0\0%c\0", 18), (b"\x1a\0\x3f\0%c\0", 4)):
        whole = host.command(cdb % full, full)[1]
        for length in (0, 1, full - 1, 64):
            expect("short answer", host.command(cdb % length, length), (0, whole[:length]))
    # Bulk-Only Mass Storage Reset in the middle of a write
    host.packet_out(1, struct.pack("<IIIBBB16s", 0x43425355, 99, 512, 0, 0, 10, struct.pack(">BBIBHB", 0x2A, 0, 1, 0, 1, 0)))
    host.packet_out(1, bytes(64))
    host.control(0x21, 0xFF)
    host.clear_halt(0x81)
    host.clear_halt(1)
    expect("ready after reset recovery", host.command(bytes(6))[0], 0)


def test_control_read_ended_early(loader):
    for request, length in ((0x100, 64), (0x200, 64), (0x303, 255)):
        for packets in (0, 1, 2):
            for slices in range(6):
                chip = new_board(loader)
                expect("boot", chip.boot(), "loader")
                host = Host(chip)
                host.bus_reset()
                host.setup(struct.pack("<BBHHH", 0x80, 6, request, 0, length))
                for _ in range(packets):
                    host.packet_in(0)
                for _ in range(slices):
                    chip.step()
                host.packet_out(0, b"")
                host.enumerate()


def test_packets_during_the_handling_of_in(loader):
    """A packet arrives at every instruction of the handling of an IN that left."""
    chip = new_board(loader)
    host = in_loader(chip)
    for instructions in range(260):
        host.control(0, 9, 1, settle=False)
        chip.step(instructions + 1)
        expect("after a status", len(host.control(0x80, 6, 0x100, 0, 18)), 18)
        host.toggle.pop((0, "in"), None)
        host.toggle.pop((0, "out"), None)
        host.setup(struct.pack("<BBHHH", 0x80, 6, 0x100, 0, 18))
        host.packet_in(0)
        chip.step(instructions + 1)
        host.packet_out(0, b"")
        expect("after a data packet", len(host.control(0x80, 6, 0x100, 0, 18)), 18)


def test_clear_halt_without_a_halt(loader):
    for ep in (0x81, 1):
        chip = new_board(loader)
        host = in_loader(chip)
        host.tag += 1
        host.packet_out(1, struct.pack("<IIIBBB16s", 0x43425355, host.tag, 0, 0, 0, 6, bytes(6)))
        for _ in range(5):
            chip.step()
        host.clear_halt(ep)
        expect("status", host.packet_in(1)[8:], bytes(5))
        expect("next command", host.command(bytes(6))[0], 0)


def test_status_not_collected(loader):
    chip = new_board(loader)
    host = in_loader(chip)
    data = b"".join(uf2(image(13, 1000)))
    host.tag += 1
    host.packet_out(1, struct.pack("<IIIBBB16s", 0x43425355, host.tag, len(data), 0, 0, 10,
                                   struct.pack(">BBIBHB", 0x2A, 0, 1, 0, len(data) // 512, 0)))
    for i in range(0, len(data), 64):
        host.packet_out(1, data[i:i + 64])
    chip.speed = 6000
    run_to_image(chip)


def test_eject(loader):
    chip = new_board(loader, image(14, 1000))
    chip.bkp[10] = MAGIC_LOADER
    host = in_loader(chip)
    expect("eject", host.command(b"\x1b\0\0\0\x02\0")[0], 0)
    run_to_image(chip)


def test_boot_paths(loader):
    img = image(15, 1000)
    chip = new_board(loader, img)
    expect("power on", chip.boot(), "image")
    top = chip.uc.mem_read(0x20000000, 10 * 1024 - 128)
    expect("SRAM kept", bytes(top), chip.sram_fill[:10 * 1024 - 128])
    for name in (0x4002101C, 0x40007000, 0xE000F000):
        expect(hex(name), chip.regs.get(name, 0), 0)
    expect("command", image_resets(chip, SFT, MAGIC_LOADER), "loader")
    expect("hang", image_resets(chip, IWDG, 0), "loader")
    expect("eject", image_resets(chip, SFT, MAGIC_NEW), "image")
    expect("software reset", image_resets(chip, SFT, heard=True), "image")
    expect("flags cleared", chip.flags, 0)
    expect("expected watchdog", image_resets(chip, IWDG, MAGIC_IMAGE, heard=True), "image")
    expect("flags kept", chip.flags, IWDG)
    chip.power_on()
    expect("power on", chip.boot(), "image")
    for i in range(3):
        expect(f"reset loop {i}", image_resets(chip, WWDG), "image")
    expect("reset loop ends", image_resets(chip, WWDG), "loader")
    chip.power_on()
    expect("power on", chip.boot(), "image")
    for i in range(3):
        expect(f"expected resets {i}", image_resets(chip, IWDG, MAGIC_IMAGE), "image")
    expect("expected resets end", image_resets(chip, IWDG, MAGIC_IMAGE), "loader")
    chip.bkp[9] = 0xFFFF
    expect("implausible count", image_resets(chip, SFT), "loader")
    chip = new_board(loader)
    expect("no image", chip.boot(), "loader")


def test_double_tap(loader):
    chip = new_board(loader, image(16, 1000))
    chip.boot()
    chip.bkp[9] = 0
    chip.reset(PIN)
    for _ in range(20):
        assert chip.step()
    expect("window open", chip.bkp[10], MAGIC_LOADER)
    chip.reset(PIN)
    expect("second tap", chip.boot(), "loader")
    chip = new_board(loader, image(16, 1000))
    chip.boot()
    chip.reset(PIN)
    expect("one tap", chip.boot(), "image")
    expect("window closed", chip.bkp[10], 0)


def test_loader_watchdog(loader):
    chip = new_board(loader)
    chip.boot()
    chip.speed = 8000
    for _ in range(200000):
        chip.step()
        if chip.resets[-1] == IWDG:
            break
    else:
        raise Timeout("no host: the loader must attach again")
    host = in_loader(chip)
    chip.speed = 8000
    n = len(chip.resets)
    start = chip.now_us
    while len(chip.resets) == n:
        elapsed = chip.now_us - start
        chip.step()
    assert 600e6 < elapsed < 645e6, elapsed
    expect("boot", chip.boot(), "loader")


def test_no_lsi(loader):
    chip = new_board(loader, image(17, 1000))
    chip.lsi_works = False
    host = in_loader(chip)
    expect("ready", host.command(bytes(6))[0], 0)
    assert not chip.iwdg["on"]


def test_exception_waits_for_watchdog(loader):
    """Runs on from the trap vector, where an exception would lead."""
    chip = new_board(loader)
    in_loader(chip)
    chip.pc = chip.uc.reg_read(UC_RISCV_REG_MTVEC) & ~0x3FF
    assert chip.pc != 0, "the core would run the loader's reset entry"
    chip.uc.reg_write(UC_RISCV_REG_PC, chip.pc)
    trap, fed = chip.pc, chip.iwdg["fed"]
    for _ in range(100):
        chip.step()
    expect("stays in the trap", chip.pc, trap)
    expect("last feed", chip.iwdg["fed"], fed)


def reset_kilopolls(mhz):
    """flash.h FLASH_RESET_KILOPOLLS: ten times the 16 s flash budget at `mhz`, in thousands
    (1024) of polls of at least 3 cycles."""
    return -(-10 * 16000 * 1000 * mhz // (3 * 1024))


def patch_word(data, old, new, skip=(0, 0)):
    """`data` with its one aligned word `old`, outside `skip`, replaced by `new`."""
    data = bytearray(data)
    at = [i for i in range(0, len(data) - 3, 4)
          if data[i:i + 4] == struct.pack("<I", old) and not skip[0] <= i < skip[1]]
    expect(f"words {old:#x}", len(at), 1)
    data[at[0]:at[0] + 4] = struct.pack("<I", new)
    return bytes(data)


def loader_with_bound(loader, kilopolls):
    """The loader with its reset wait bound, `flash_reset_kilopolls`, replaced."""
    return patch_word(loader, reset_kilopolls(96), kilopolls)


def leave_through_eject(chip):
    chip.bkp[10] = MAGIC_LOADER
    host = in_loader(chip)
    expect("eject", host.command(b"\x1b\0\0\0\x02\0")[0], 0)
    run_to_image(chip)


def expect_caught(run):
    """Negative control: `run` must fail on a software reset during a flash operation."""
    try:
        run()
    except AssertionError as err:
        if "software reset while the flash controller is busy" in str(err):
            return
        raise
    raise AssertionError("the model did not catch the reset during the operation")


def test_leave_waits_for_the_controller(loader):
    """The reset after an eject comes only once BSY and WRBSY are clear."""
    for flag in ("bsy", "wrbsy"):
        chip = new_board(loader, image(18, 1000))
        chip.detach_busy = {flag: 50e3}
        leave_through_eject(chip)
        expect("reset", chip.resets[-1], SFT)
        waited = chip.reset_times[-1] - chip.detached_at[0]
        assert 50e3 <= waited < 51e3, f"{flag}: reset {waited} µs after the detach, busy for 50 ms"


def test_upload_waits_for_each_command_to_end(loader):
    """BSY shows only some time after STRT or PGSTRT (RM §32.5.6): each operation still ends
    before the next write to the controller, and the reset after the upload finds it idle."""
    chip = new_board(loader)
    chip.launch_us = lambda op: 300
    chip.busy_us = lambda op: 2000
    host = in_loader(chip)
    img = image(19, 3000)
    blocks = uf2(img)
    for i in range(0, len(blocks), 8):
        expect("write", host.write(100 + i, b"".join(blocks[i:i + 8])), 0)
    run_to_image(chip)
    expect("flash", chip.image_flash()[:len(img)], img)
    expect("resets during an operation", chip.busy_resets, [])


# The updater (docs/design/ch32v203-uf2-loader-update.md)

FILES = {}  # --updater, --standin, --symbols
CACHE = {}
ERASED_PAGE = ERASED * (PAGE // 4)


def need(option):
    if option not in FILES:
        raise Timeout(f"this test needs --{option}")
    return FILES[option]


def read_uf2(path):
    """The bytes a UF2 file puts in flash, from its lowest address, gaps erased."""
    data = open(path, "rb").read()
    blocks = {}
    for i in range(0, len(data), 512):
        m0, m1, _, address, size, _, _, family = struct.unpack_from("<8I", data, i)
        assert (m0, m1, family) == (0x0A324655, 0x9E5D5157, 0x699B62EC)
        blocks[address & 0xFFFFFF] = data[i + 32:i + 32 + size]
    base = min(blocks)
    out = bytearray(ERASED * ((max(a + len(d) for a, d in blocks.items()) - base + 3) // 4))
    for address, chunk in blocks.items():
        out[address - base:address - base + len(chunk)] = chunk
    expect("updater base", base, IMAGE)
    return bytes(out)


def updater():
    if "updater" not in CACHE:
        CACHE["updater"] = read_uf2(need("updater"))
    return CACHE["updater"]


def standin():
    """A loader built to stand in for an older one, its code moved by standin.S, made what the
    releases before the record were: version 1.0.0, no record, and its padding zeros."""
    if "standin" not in CACHE:
        data = bytearray(load_elf(need("standin")))
        data += (ERASED * (IMAGE // 4))[len(data):]
        line, old_line = version_line(data), b"UF2 Bootloader v1.0.0\n"
        assert line != old_line and len(line) == len(old_line), line
        expect("version lines in the stand-in", data.count(line), 1)
        data = data.replace(line, old_line)
        data[RECORD:IMAGE] = ERASED * ((IMAGE - RECORD) // 4)
        for page in range(0, IMAGE, PAGE):
            if data[page:page + PAGE] == ERASED_PAGE:
                data[page:page + PAGE] = bytes(PAGE)
        CACHE["standin"] = bytes(data)
    return CACHE["standin"]


def version_line(loader):
    version, = struct.unpack_from("<I", loader, RECORD + 8)
    return b"UF2 Bootloader v%d.%d.%d\n" % (version >> 16, version >> 8 & 0xFF, version & 0xFF)


def update_board(installed, loader, first_page=None):
    """`installed` in pages 0 to 31, the updater behind it; the board is powered on."""
    chip = Chip(installed)
    image = updater() if first_page is None else first_page + updater()[PAGE:]
    ctypes.memmove(ctypes.addressof(chip.flash) + IMAGE, image, len(image))
    chip.run_image = True
    if "stub" in CACHE:
        chip.page0_names = {"old": installed[:PAGE], "new": loader[:PAGE], "stub": CACHE["stub"]}
    return chip


def with_stub(loader, pages):
    return CACHE["stub"] + pages[PAGE:IMAGE]


def settle(chip, eject=True, limit=200000):
    """Runs until a loader attaches with an empty image area (with eject, else any loader that
    attaches), a reset finds a BOOT0-only page 0, or the chip waits without a watchdog."""
    for _ in range(limit):
        chip.step(2000)
        if chip.boot0:
            return "boot0"
        if chip.waiting:
            return "waiting"
        if chip.attached:
            host = Host(chip)
            host.enumerate()
            if eject and not chip.blank():
                expect("eject", host.command(b"\x1b\0\0\0\x02\0")[0], 0)
                continue
            return host
    raise Timeout("settle")


def operations(chip, start=0):
    return [(op["kind"], op["page"]) for op in chip.ops[start:]]


def clean_operations():
    window = [("erase", 0), ("program", 0)]
    pages = [(kind, page * PAGE) for page in range(1, LOADER_PAGES) for kind in ("erase", "program")]
    return window + pages + window + [("erase", IMAGE)]


def expect_new_loader(chip, host, loader):
    assert host != "boot0" and host != "waiting", host
    expect("version", host.read(66, 1).split(b"Model")[0], version_line(loader))
    expect("loader", chip.flash.raw[:IMAGE] == loader, True)
    assert chip.blank(), "the image area is not empty"


def clean_run(loader):
    """The update of the stand-in, without a cut. Keeps the stub it writes."""
    if "clean" not in CACHE:
        old = standin()
        for page in range(0, IMAGE, PAGE):
            assert old[page:page + PAGE] != loader[page:page + PAGE], f"the stand-in equals page {page:#x}"
        chip = update_board(old, loader)
        expect_new_loader(chip, settle(chip), loader)
        expect("operations", operations(chip), clean_operations())
        CACHE["stub"] = chip.ops[1]["data"]
        CACHE["clean"] = chip
    return CACHE["clean"]


def expect_boot0_pages(chip, old, loader):
    """Every page but page 0 holds its old content, its new content or erased flash."""
    for page in range(PAGE, IMAGE, PAGE):
        content = chip.flash.raw[page:page + PAGE]
        assert content in (old[page:page + PAGE], loader[page:page + PAGE], ERASED_PAGE), hex(page)
    first = chip.flash.raw[IMAGE:IMAGE + PAGE]
    assert first in (updater()[:PAGE], ERASED_PAGE), "the updater's first page"
    expect("updater", chip.flash.raw[IMAGE + PAGE:IMAGE + len(updater())], updater()[PAGE:])


def cut_sweep(loader, tears):
    old = standin()
    count = len(clean_run(loader).ops)
    found = {}
    for tear in tears:
        for how in ("power", "pin"):
            boot0 = []
            for after in range(0 if tear is None else 1, count + 1):
                chip = update_board(old, loader)
                chip.cut = dict(after=after, how=how, tear=tear)
                result = settle(chip)
                if result == "boot0":
                    expect_boot0_pages(chip, old, loader)
                    boot0.append((after, chip.boot0))
                else:
                    expect_new_loader(chip, result, loader)
            found[tear, how] = boot0
    return count, found


def test_update_power_cut_after_every_operation(loader):
    count, found = cut_sweep(loader, [None])
    for how in ("power", "pin"):
        expect(f"BOOT0-only cuts, {how}", found[None, how], [(1, "page 0 erased"), (count - 2, "page 0 erased")])
    print("     ", count, "operations; BOOT0-only after", [after for after, _ in found[None, "power"]])


def test_update_power_cut_during_every_operation(loader):
    count, found = cut_sweep(loader, ["first", "second"])
    page0 = [n + 1 for n, (kind, page) in enumerate(clean_operations()) if page == 0]
    for key, boot0 in found.items():
        expect(f"BOOT0-only tears, {key}", boot0, [(n, "page 0 torn") for n in page0])
    print("     ", "BOOT0-only during", page0)


def test_update_slow_page0(loader):
    clean_run(loader)
    chip = update_board(standin(), loader)
    chip.busy_us = lambda op: 100_000 if op["page"] == 0 else 0
    expect_new_loader(chip, settle(chip), loader)
    expect("one attempt per window", operations(chip), clean_operations())


def test_update_equal_loader(loader):
    clean_run(loader)
    chip = update_board(load_elf(FILES["loader"]), loader)
    expect_new_loader(chip, settle(chip), loader)
    expect("operations", operations(chip), [("erase", IMAGE)])


def test_update_through_the_loader(loader):
    clean_run(loader)
    installed = bytearray(loader)
    installed[RECORD + 8] ^= 1
    chip = update_board(bytes(installed), loader, first_page=ERASED_PAGE)
    ctypes.memmove(ctypes.addressof(chip.flash) + IMAGE, ERASED * (FLASH_SIZE // 4 - IMAGE // 4), FLASH_SIZE - IMAGE)
    host = settle(chip, eject=False)
    data = open(need("updater"), "rb").read()
    for i in range(0, len(data), 4096):
        expect("write", host.write(100 + i // 512, data[i:i + 4096]), 0)
    uploaded = len(chip.ops)
    # The loader resets into the updater once the file is in flash.
    for _ in range(200000):
        if not chip.attached:
            break
        chip.step(2000)
    else:
        raise Timeout("the loader starts the updater")
    expect_new_loader(chip, settle(chip), loader)
    window = [("erase", 0), ("program", 0)]
    expect("operations", operations(chip, uploaded),
           window + [("erase", 31 * PAGE), ("program", 31 * PAGE)] + window + [("erase", IMAGE)])


def test_update_refused(loader):
    clean_run(loader)
    old = standin()
    no_line = old.replace(b"Board-ID: CH32V203G6-QTPy\n", b"Board-XX: CH32V203G6-QTPy\n")
    assert no_line != old
    cases = [(f"WPR bit {bit}", loader, "wpr", ~(1 << bit) & 0xFFFFFFFF) for bit in (0, 1, 2)]
    cases += [("RDPRT", loader, "obr", 1 << 2 | 1 << 1), ("OBERR", loader, "obr", 1 << 2 | 1),
              ("IWDG_SW", loader, "obr", 0), ("flash size", loader, "flash_kib", 64),
              ("chip ID", loader, "chip_id", 0x20360511), ("chip family", loader, "chip_id", 0x20350510),
              ("board line", no_line, None, None)]
    for name, installed, field, value in cases:
        chip = update_board(installed, loader)
        if field:
            setattr(chip, field, value)
            chip.power_on()
        host = settle(chip, eject=False)
        assert host not in ("boot0", "waiting"), (name, host)
        expect(name, chip.flash.raw[:IMAGE] == installed, True)
        ops = operations(chip)
        assert ops and all(op == ("erase", IMAGE) for op in ops), (name, ops)
        if name == "WPR bit 2":
            expect(name, chip.flash.raw[IMAGE:IMAGE + len(updater())], updater())
            expect(name + ": updater starts", len(ops), 4)
        else:
            expect(name, ops, [("erase", IMAGE)])
            assert chip.blank()


def test_update_page_never_verifies(loader):
    clean_run(loader)
    old = standin()
    chip = update_board(old, loader)
    chip.break_program = 5 * PAGE
    expect("end", settle(chip), "waiting")
    expect("page 0", chip.flash.raw[:PAGE], CACHE["stub"])
    expect("IWDG resets", chip.resets.count(IWDG), 8)
    expect("resume count", chip.bkp[8], 7)
    assert not chip.iwdg["on"]
    for page in range(1, 6):
        assert operations(chip).count(("erase", page * PAGE)) <= 8, page
    for page in range(6 * PAGE, IMAGE, PAGE):
        assert chip.flash.raw[page:page + PAGE] in (old[page:page + PAGE], loader[page:page + PAGE]), hex(page)


def stub_board(loader, lsi=True):
    chip = update_board(with_stub(loader, standin()), loader)
    chip.lsi_works = lsi
    chip.power_on()
    return chip


def test_update_without_lsi(loader):
    clean_run(loader)
    chip = stub_board(loader, lsi=False)
    expect_new_loader(chip, settle(chip), loader)
    waited = chip.ops[0]["at"] - max(t for t in chip.reset_times if t <= chip.ops[0]["at"])
    assert 100e3 <= waited < 130e3, f"first operation {waited} µs after the reset"
    for passes in ("once", "every"):
        chip = stub_board(loader, lsi=False)
        stuck = []

        def busy(op):
            if op["kind"] == "erase" and op["page"] == 7 * PAGE and (passes == "every" or not stuck):
                stuck.append(op)
                return 20e6
            return 0
        chip.busy_us = busy
        result = settle(chip)
        reset = next(r for r in chip.sft_resets if r["at"] > stuck[0]["at"])
        # The last SysTick read is the deadline check that ends the operation.
        gave_up = reset["last_tick"][0] - stuck[0]["at"]
        assert 16e6 - 1e3 <= gave_up < 16.5e6, f"deadline reached after {gave_up} µs"
        waited = reset["at"] - stuck[0]["at"]
        assert 20e6 <= waited < 20.1e6, f"reset {waited} µs after the operation, which ends at 20 s"
        if passes == "once":
            expect_new_loader(chip, result, loader)
        else:
            expect("end", result, "waiting")
            expect("resume count", chip.bkp[8], 7)
            expect("stuck erases", len(stuck), 7)


def updater_with_bound(chip, loader, kilopolls):
    """The updater in `chip` with its reset wait bound, `flash_reset_kilopolls`, replaced. The
    loader it carries has a bound of its own, which stays."""
    payload = updater().find(loader)
    patched = patch_word(updater(), reset_kilopolls(8), kilopolls, (payload, payload + IMAGE))
    ctypes.memmove(ctypes.addressof(chip.flash) + IMAGE, patched, len(patched))


def page7_erase(op):
    """The erase of page 7 by the first resume."""
    return op["kind"] == "erase" and op["page"] == 7 * PAGE and op["resumes"] == 1


def test_update_stop_waits_for_the_controller(loader):
    """A stop without the IWDG resets only once the operation that reached its deadline has
    ended: WRBSY clear, and for an erase whose BSY never showed, its EOP set."""
    clean_run(loader)
    for case in ("wrbsy", "hidden"):
        chip = stub_board(loader, lsi=False)
        if case == "wrbsy":
            chip.wrbsy_us = lambda page, word: 20e6 if page == 7 * PAGE and word == 10 and chip.bkp.get(8) == 1 else 0
        else:
            chip.launch_us = lambda op: 20e6 if page7_erase(op) else 0
        result = settle(chip)
        erase = next(op for op in chip.ops if page7_erase(op))
        reset = next(r for r in chip.sft_resets if r["at"] > erase["at"])
        waited = reset["at"] - erase["at"]
        assert 20e6 <= waited < 20.5e6, f"{case}: reset {waited} µs after the erase, busy until 20 s"
        expect_new_loader(chip, result, loader)


def test_update_trap_waits_for_the_controller(loader):
    """An exception without the IWDG resets from update_trap only once the operation it
    interrupted has ended: BSY clear, and for an erase whose BSY has not shown yet, its EOP."""
    clean_run(loader)
    for case in ("bsy", "hidden"):
        chip = stub_board(loader, lsi=False)
        chip.trap_on = page7_erase
        if case == "bsy":
            chip.busy_us = lambda op: 100e3 if page7_erase(op) else 0
        else:
            chip.launch_us = lambda op: 100e3 if page7_erase(op) else 0
        result = settle(chip)
        erase = next(op for op in chip.ops if page7_erase(op))
        reset = next(r for r in chip.sft_resets if r["at"] > erase["at"])
        waited = reset["at"] - erase["at"]
        assert 100e3 <= waited < 101e3, f"{case}: reset {waited} µs after the erase, busy for 100 ms"
        expect_new_loader(chip, result, loader)


def test_reset_wait_patched_out(loader):
    """Negative control: with the bound of the wait patched to no poll at all, each reset site
    resets during the operation, and the model catches it."""
    clean_run(loader)
    chip = new_board(loader_with_bound(loader, 0), image(18, 1000))
    chip.detach_busy = {"bsy": 50e3}
    expect_caught(lambda: leave_through_eject(chip))
    # The stop in update_main, after an erase that reached its deadline.
    chip = stub_board(loader, lsi=False)
    updater_with_bound(chip, loader, 0)
    chip.busy_us = lambda op: 20e6 if page7_erase(op) else 0
    expect_caught(lambda: settle(chip))
    # update_trap, during an erase.
    chip = stub_board(loader, lsi=False)
    updater_with_bound(chip, loader, 0)
    chip.trap_on = page7_erase
    chip.busy_us = lambda op: 100e3 if page7_erase(op) else 0
    expect_caught(lambda: settle(chip))


def test_reset_wait_is_bounded(loader):
    """A controller that never ends its operation: each reset site polls FLASH_STATR as often as
    its bound says, here patched to 2048 polls, and then resets anyway."""
    clean_run(loader)
    polls = 2 * 1024
    chip = new_board(loader_with_bound(loader, 2), image(18, 1000))
    chip.detach_busy = {"bsy": float("inf")}
    chip.allow_busy_reset = True
    leave_through_eject(chip)
    expect("leave: polls", chip.sft_resets[0]["reads"] - chip.detached_at[1], polls)
    for site in ("stop", "trap"):
        chip = stub_board(loader, lsi=False)
        updater_with_bound(chip, loader, 2)
        chip.allow_busy_reset = True
        chip.busy_us = lambda op: float("inf") if page7_erase(op) else 0
        if site == "trap":
            chip.trap_on = page7_erase
        result = settle(chip)
        erase = next(op for op in chip.ops if page7_erase(op))
        reset = next(r for r in chip.sft_resets if r["at"] > erase["at"])
        # The stop polls after the deadline check that ended the erase, the trap right after STRT.
        since = reset["last_tick"][1] if site == "stop" else erase["reads"]
        expect(f"{site}: polls", reset["reads"] - since, polls)
        expect(f"{site}: resets during an operation", len(chip.busy_resets), 1)
        expect_new_loader(chip, result, loader)


PVD_BEFORE = {0, 64, 66} | set(range(2, 64))  # operations done when a reading is due


def expect_pvd_reads(chip):
    """Two reads 1 ms apart before each due operation, none inside a page-0 window."""
    reads = {}
    for since, done, value, resets in chip.pvd_reads:
        reads.setdefault(done, []).append(since)
    expect("readings", sorted(reads), sorted(PVD_BEFORE))
    for done, times in reads.items():
        expect(f"reads before operation {done + 1}", len(times), 2)
        assert times[0] >= 10e3, times
        assert 1e3 <= times[1] - times[0] < 1.2e3, times


def test_update_low_supply(loader):
    clean = clean_run(loader)
    expect_pvd_reads(clean)
    old = standin()
    chip = update_board(old, loader)
    chip.pvdo = lambda c: int(len(c.ops) == 0)
    host = settle(chip, eject=False)
    expect("no write", operations(chip), [])
    expect("old loader", chip.flash.raw[:IMAGE] == old, True)
    expect("loader mode", chip.resets[-1], IWDG)
    chip = update_board(old, loader)
    chip.pvdo = lambda c: int(len(c.ops) == 14 and IWDG not in c.resets[1:])
    expect_new_loader(chip, settle(chip), loader)
    expect("stopped before page 7", chip.ops[14]["page"], PAGE)
    expect("resumed", chip.ops[14]["resumes"], 1)
    chip = stub_board(loader, lsi=False)
    chip.pvdo = lambda c: int(c.clock_us < 300e3)
    expect_new_loader(chip, settle(chip), loader)
    low = [r for r in chip.pvd_reads if r[2]]
    assert low and all(r[1] == 0 for r in low), "a low reading after a write"
    assert chip.resets.count(SFT) >= 2, chip.resets
    expect("counted once", chip.ops[0]["resumes"], 1)


def test_update_pvd_settle(loader):
    clean_run(loader)
    old = standin()
    for wrong_us in (0, 1000, 5000, 9000, 9990):
        chip = update_board(old, loader)
        chip.pvdo = lambda c: int(c.clock_us - c.pvde_at >= wrong_us)
        settle(chip, eject=False)
        expect(f"start, {wrong_us} µs", operations(chip), [])
        expect("old loader", chip.flash.raw[:IMAGE] == old, True)
        chip = stub_board(loader)
        chip.bkp[8] = 3
        chip.pvdo = lambda c: int(c.clock_us - c.pvde_at >= wrong_us)
        before = chip.flash.raw[:]
        resets = len(chip.resets)
        while len(chip.resets) == resets:
            chip.step(2000)
        expect(f"stub, {wrong_us} µs", operations(chip), [])
        expect("flash", chip.flash.raw[:] == before, True)
        expect("resume count", chip.bkp[8], 3)


def test_loader_fill(loader):
    """Every byte of the 8 KiB that no symbol covers reads as erased flash."""
    expect("length", len(loader), IMAGE)
    path = need("symbols")
    expect("the build with symbols holds the loader's bytes", load_elf(path) == loader, True)
    covered = bytearray(IMAGE)
    for address, size in elf_symbols(path):
        end = min(address + size, IMAGE)
        covered[address:end] = b"\1" * (end - address)
    wrong = [hex(a) for a in range(IMAGE) if not covered[a] and loader[a] != ERASED[a % 4]]
    expect("bytes no symbol covers that are not erased flash", wrong, [])
    chip = new_board(loader)
    in_loader(chip)
    trap = chip.uc.reg_read(UC_RISCV_REG_MTVEC) & ~0x3FF
    for name, address in (("before the record", RECORD - 4), ("before the trap", trap - 4)):
        expect(name + " lies in a gap", covered[address:address + 4], bytes(4))
    if "updater" in FILES:
        assert loader in updater(), "the payload is not the loader"


def test_update_torn_first_page(loader):
    clean_run(loader)
    jump = struct.pack("<I", 0x0000006F | (RESUME - IMAGE) >> 1 << 21)
    chip = update_board(loader, loader, first_page=jump + ERASED_PAGE[4:])
    host = settle(chip, eject=False)
    assert host not in ("boot0", "waiting"), host
    expect("operations", operations(chip), [("erase", IMAGE)])
    expect("loader", chip.flash.raw[:IMAGE] == loader, True)
    assert chip.blank()


def load_elf(path):
    data = open(path, "rb").read()
    phoff, = struct.unpack_from("<I", data, 28)
    phentsize, phnum = struct.unpack_from("<HH", data, 42)
    out = bytearray()
    for i in range(phnum):
        kind, offset, _, paddr, filesz = struct.unpack_from("<5I", data, phoff + i * phentsize)
        if kind == 1 and filesz and paddr < FLASH_SIZE:
            out.extend(b"\0" * (paddr + filesz - len(out)))
            out[paddr:paddr + filesz] = data[offset:offset + filesz]
    return bytes(out)


def elf_symbols(path):
    """The address and size of every symbol with a size below the image area."""
    data = open(path, "rb").read()
    shoff, = struct.unpack_from("<I", data, 32)
    shentsize, shnum = struct.unpack_from("<HH", data, 46)
    out = []
    for i in range(shnum):
        _, kind, _, _, offset, size, _, _, _, entsize = struct.unpack_from("<10I", data, shoff + i * shentsize)
        if kind == 2:  # SHT_SYMTAB
            for j in range(offset, offset + size, entsize):
                _, value, sym_size = struct.unpack_from("<3I", data, j)
                if sym_size and value < IMAGE:
                    out.append((value, sym_size))
    assert out, "no symbols"
    return out


def upload_file(loader, path):
    chip = new_board(loader)
    host = in_loader(chip)
    data = open(path, "rb").read()
    for i in range(0, len(data), 4096):
        expect("write", host.write(100 + i // 512, data[i:i + 4096]), 0)
    run_to_image(chip)
    for i in range(0, len(data), 512):
        address, size = struct.unpack_from("<II", data, i + 12)
        address &= 0xFFFFFF
        expect(hex(address), chip.flash.raw[address:address + size], data[i + 32:i + 32 + size])


def main():
    FILES["loader"] = sys.argv[1]
    loader = load_elf(sys.argv[1])
    assert len(loader) <= IMAGE
    wanted = sys.argv[2:]
    while wanted[:1] in (["--updater"], ["--standin"], ["--symbols"]):
        FILES[wanted[0][2:]] = wanted[1]
        wanted = wanted[2:]
    if wanted[:1] == ["--file"]:
        upload_file(loader, wanted[1])
        print("ok  ", wanted[1])
        wanted = wanted[2:]
    unknown = [name for name in wanted if not name.startswith("test_") or name not in globals()]
    if unknown:
        sys.exit(f"no such test: {' '.join(unknown)}")
    failed = 0
    for name, test in list(globals().items()):
        if name.startswith("test_") and (not wanted or name in wanted):
            try:
                test(loader)
                print("ok  ", name)
            except (AssertionError, Timeout, Stall, UcError) as err:
                failed += 1
                print("FAIL", name, type(err).__name__, err)
                if wanted:
                    raise
    sys.exit(failed != 0)


if __name__ == "__main__":
    main()
