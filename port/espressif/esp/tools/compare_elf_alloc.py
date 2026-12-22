"""Compare addresses and contents of allocated little-endian ESP ELF32 sections."""

import struct
import sys
from pathlib import Path


def allocated_sections(path):
    elf = Path(path).read_bytes()
    if elf[:7] != b"\x7fELF\x01\x01\x01":
        raise ValueError(f"{path} is not a little-endian ELF32 image")
    shoff = struct.unpack_from("<I", elf, 32)[0]
    shsize, shnum, shstr = struct.unpack_from("<HHH", elf, 46)
    sections = [struct.unpack_from("<10I", elf, shoff + shsize * i) for i in range(shnum)]
    strings = sections[shstr][4]
    result = []
    for name, kind, flags, address, offset, size, _, _, alignment, _ in sections:
        if flags & 2 and size:
            start = strings + name
            label = elf[start : elf.index(b"\0", start)]
            data = None if kind == 8 else elf[offset : offset + size]
            result.append((label, kind, flags, address, size, alignment, data))
    return sorted(result)


sys.exit(allocated_sections(sys.argv[1]) != allocated_sections(sys.argv[2]))
