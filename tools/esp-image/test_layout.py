"""Link over-aligned constants with the real scripts, then inspect ESP images."""

import hashlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def run(*args):
    subprocess.run(args, check=True)


def check_image(path):
    image = path.read_bytes()
    assert image[0] == 0xE9
    offset = 24
    mapped = []
    checksum = 0xEF
    for _ in range(image[1]):
        address, size = struct.unpack_from("<II", image, offset)
        offset += 8
        assert size % 4 == 0 and size < 0x1000000
        data = image[offset:offset + size]
        assert len(data) == size
        for byte in data:
            checksum ^= byte
        if 0x40000000 <= address < 0x44000000:
            assert offset % 0x10000 == address % 0x10000
            mapped.append((address, data))
        offset += size
    assert len(mapped) == 2
    assert [address for address, _ in mapped] == [0x40000020, 0x40010020], [(hex(a), len(d)) for a, d in mapped]
    rodata = mapped[0][1]
    assert struct.unpack_from("<I", rodata)[0] == 0xABCD5432
    assert rodata[256:288] == bytes(32)
    assert rodata[288:296] == b"RODATA!!"
    assert struct.unpack_from("<I", mapped[1][1])[0] == 0x13
    checksum_offset = (offset + 16) // 16 * 16 - 1
    assert image[checksum_offset] == checksum
    assert hashlib.sha256(image[:-32]).digest() == image[-32:]


def main():
    zig, converter, root = sys.argv[1:]
    root = Path(root)
    with tempfile.TemporaryDirectory(prefix="esp-layout-") as scratch:
        scratch = Path(scratch)
        assembly = scratch / "app.S"
        assembly.write_text('''
.section .app_desc,"a"
.long 0xABCD5432
.zero 252
.section .rodata,"a"
.balign 64
.ascii "RODATA!!"
.section .text,"ax"
.global _start
_start:
.long 0x13
''')
        for chip in ("esp32_p4", "esp32_s31"):
            script = (root / "port/espressif/esp/ld" / chip / "image_boot_sections.ld").read_text()
            for broken in (True, False):
                layout = scratch / "layout.ld"
                body = script
                if broken:
                    # Reproduce the original linker gap, without its new assertion.
                    body = body.replace("ALIGN(ALIGNOF(.flash.rodata))", "ALIGN(16)")
                    body = "\n".join(line for line in body.splitlines() if "ASSERT(ADDR(.flash.appdesc)" not in line)
                layout.write_text('''MEMORY {
IROM (rx) : ORIGIN = 0x40000000, LENGTH = 4M
IRAM (rw) : ORIGIN = 0x4ff40000, LENGTH = 256K
BOOT_RAM (rwx) : ORIGIN = 0x4ff00000, LENGTH = 128K
}
''' + body)
                elf = scratch / "app.elf"
                run(zig, "cc", "-target", "riscv32-freestanding-none", "-nostdlib",
                    f"-Wl,-T,{layout}", "-Wl,-e,_start", str(assembly), "-o", str(elf))
                image = scratch / "app.bin"
                args = [converter, f"--chip_id={chip}", "--flash_freq=40m",
                        "--flash_mode=dio", "--flash_size=4mb", f"--output={image}"]
                if chip == "esp32_p4":
                    args.extend(["--min_rev=0", "--max_rev=199"])
                args.append(str(elf))
                if broken:
                    result = subprocess.run(args, capture_output=True, text=True)
                    assert result.returncode != 0
                    assert "InvalidFlashSegmentLayout" in result.stderr, result.stderr
                    assert "Keep appdesc and rodata contiguous" in result.stderr
                    assert not image.exists()
                else:
                    run(*args)
                    check_image(image)
                    image.unlink()
                    result = subprocess.run([*args[:-1], "--ram_only", args[-1]], capture_output=True, text=True)
                    assert result.returncode != 0
                    assert "must not contain flash-mapped segments" in result.stderr
                    assert not image.exists()
                    if chip == "esp32_p4":
                        # P4's PT_LOAD prefix handling preserves the same layout.
                        run(*args[:-1], "--segments", args[-1])
                        check_image(image)
                        image.unlink()
        # C6 flashless images are consumed by the ROM loader, not IDF.
        layout.write_text('''SECTIONS {
. = 0x40800000;
.text : { *(.text*) }
/DISCARD/ : { *(.app_desc) *(.rodata) }
}
''')
        run(zig, "cc", "-target", "riscv32-freestanding-none", "-nostdlib",
            f"-Wl,-T,{layout}", "-Wl,-e,_start", str(assembly), "-o", str(elf))
        args = [converter, "--chip_id=esp32_c6", "--flash_freq=40m",
                "--flash_mode=dio", "--flash_size=4mb", f"--output={image}"]
        result = subprocess.run([*args, str(elf)], capture_output=True, text=True)
        assert result.returncode != 0 and "InvalidFlashSegmentLayout" in result.stderr
        assert not image.exists()
        run(*args, "--ram_only", str(elf))
        data = image.read_bytes()
        assert data[1] == 1
        assert struct.unpack_from("<III", data, 24) == (0x40800000, 4, 0x13)
    print("P4/S31: original three-section layout refused; aligned layout maps two segments")


if __name__ == "__main__":
    main()
