#!/usr/bin/env python3
"""Run the linked UF2 loader against a model of the chip and of a USB host.

    pip install unicorn
    emulate.py loader.elf [--file image.uf2] [test ...]

With --file it uploads that file as well, and checks that it starts.

The model covers what the loader touches: flash with its erase and program sequence, the
independent watchdog, backup registers, reset flags, SysTick and the USBD peripheral with
its data toggles. The host enumerates the loader and talks bulk-only mass storage to it.
It does not model timing on the bus or flash wait states; those need the board.
"""
import ctypes
import random
import struct
import sys

from unicorn import UC_ARCH_RISCV, UC_HOOK_MEM_WRITE, UC_MODE_RISCV32, UC_PROT_ALL, Uc, UcError
from unicorn.riscv_const import UC_RISCV_REG_MTVEC, UC_RISCV_REG_PC

FLASH_SIZE = 224 * 1024
IMAGE = 0x2000
ERASED = struct.pack("<I", 0xE339E339)
PAGE = 256
MAGIC_LOADER, MAGIC_IMAGE, MAGIC_NEW = 0x624C, 0x4170, 0x7055
PIN, POR, SFT, IWDG, WWDG = (1 << n for n in (26, 27, 28, 29, 30))
ACK, NAK, STALL, OFF = 3, 2, 1, 0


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
        self.break_program = None
        self.programmed_page = -1  # page address whose programming goes wrong
        self.locked = True
        self.resets = []
        self.power_on()

    # Resets

    def power_on(self):
        self.bkp = {}
        self.flags = 0
        self.reset(POR | PIN)

    def reset(self, flag):
        self.resets.append(flag)
        self.flags |= flag
        self.now_us = 0
        self.ticks = 0
        self.regs = {}
        self.iwdg = dict(on=False, unlocked=False, psc=0, rlr=0xFFF, fed=0)
        self.lsion = False
        self.locked = self.fast_locked = True
        self.epr = [0] * 8
        self.istr = 0
        self.cntr = 3
        self.daddr = 0
        self.pma = [0] * 256
        self.attached = False
        self.pending_reset = None
        self.image_running = False
        self.pc = 0
        self.speed = 40  # SysTick ticks per read
        uc = self.uc = Uc(UC_ARCH_RISCV, UC_MODE_RISCV32)
        uc.mem_map_ptr(0, FLASH_SIZE, UC_PROT_ALL, ctypes.addressof(self.flash))
        uc.mem_map_ptr(0x08000000, FLASH_SIZE, UC_PROT_ALL, ctypes.addressof(self.flash))
        uc.mem_map(0x20000000, 12 * 1024)
        self.sram_fill = bytes(random.Random(1).randbytes(10 * 1024))
        uc.mem_write(0x20000000, self.sram_fill)
        uc.mem_map(0x1FFFF000, 0x1000)
        uc.mem_write(0x1FFFF7E8, bytes(range(0x10, 0x1C)))
        for base in (0x40000000, 0x40010000, 0x40020000, 0xE0000000):
            uc.mmio_map(base, 0x10000, self.read, base, self.write, base)
        uc.hook_add(UC_HOOK_MEM_WRITE, self.flash_write, begin=0, end=FLASH_SIZE - 1)
        uc.hook_add(UC_HOOK_MEM_WRITE, self.flash_write, begin=0x08000000, end=0x08000000 + FLASH_SIZE - 1)

    # Time

    def advance(self):
        self.ticks += self.speed
        fast = self.regs.get(0x40021004, 0) & 3 == 2
        self.now_us += self.speed / (12 if fast else 1)
        w = self.iwdg
        if w["on"] and self.now_us - w["fed"] > (w["rlr"] + 1) * (4 << min(w["psc"], 6)) * 1e6 / 40000:
            self.pending_reset = IWDG
            self.uc.emu_stop()

    # Registers

    def read(self, uc, offset, size, base):
        a = base + offset
        if a == 0xE000F008:
            self.advance()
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
            return 0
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
            self.regs[a] = v
            self.attached = bool(v & 2)
        elif a == 0x40022004:
            self.locked = self.locked and v != 0xCDEF89AB
        elif a == 0x40022024:
            self.fast_locked = self.fast_locked and v != 0xCDEF89AB
        elif a == 0x40022010:
            self.regs[a] = v
            if v & 0x8080:
                self.locked, self.fast_locked = self.locked or v & 0x80, self.fast_locked or v & 0x8000
                return
            assert not self.locked and not self.fast_locked
            if v >> 17 & 1 and v >> 6 & 1:
                page = self.regs[0x40022014]
                assert page % PAGE == 0 and 0x08000000 + IMAGE <= page < 0x08000000 + FLASH_SIZE
                ctypes.memmove(ctypes.addressof(self.flash) + page - 0x08000000, ERASED * (PAGE // 4), PAGE)
            if v >> 21 & 1 and self.break_program == self.programmed_page:
                ctypes.memset(ctypes.addressof(self.flash) + self.break_program, 0, 4)
        elif a == 0xE000E048 and v == 0xBEEF0080:
            self.pending_reset = SFT
            uc.emu_stop()
        else:
            self.regs[a] = v

    def flash_write(self, uc, access, address, size, value, data):
        offset = address & 0xFFFFFF
        assert address >= 0x08000000 + IMAGE and size == 4
        assert self.regs.get(0x40022010) == 1 << 16 and not self.fast_locked
        assert self.flash.raw[offset:offset + 4] == ERASED, "programming a word that is not erased"
        self.programmed_page = offset & -PAGE

    # Execution

    def step(self, instructions=400):
        """Runs a slice. Returns False once the image has started."""
        if self.image_running:
            return False
        self.uc.emu_start(self.pc, IMAGE, count=instructions)
        self.pc = self.uc.reg_read(UC_RISCV_REG_PC)
        if self.pending_reset:
            self.reset(self.pending_reset)
        elif self.pc == IMAGE:
            self.image_running = True
            return False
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
    loader = load_elf(sys.argv[1])
    assert len(loader) <= IMAGE
    wanted = sys.argv[2:]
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
