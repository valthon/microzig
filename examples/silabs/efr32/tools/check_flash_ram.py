"""Check that the linked MSC mutation routine is self-contained in RAM that startup copies."""
import struct
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check(path):
    elf = path.read_bytes()
    require(elf[:7] == b"\x7fELF\x01\x01\x01", "expected little-endian ELF32")
    header = struct.unpack_from("<16sHHIIIIIHHHHHH", elf)
    _, kind, machine, _, _, phoff, shoff, _, _, phsize, phnum, shsize, shnum, _ = header
    require(kind == 2 and machine == 40, "expected linked ARM executable")
    sections = [struct.unpack_from("<10I", elf, shoff + shsize * i) for i in range(shnum)]

    def section_bytes(section):
        return elf[section[4]:section[4] + section[5]]

    symbol_tables = [s for s in sections if s[1] == 2]
    require(len(symbol_tables) == 1, "expected one symbol table")
    table = symbol_tables[0]
    names = section_bytes(sections[table[6]])
    symbols = {}
    for name, address, size, info, _, section in struct.iter_unpack("<IIIBBH", section_bytes(table)):
        end = names.index(0, name)
        symbols[names[name:end]] = address, size, info, section

    address, size, info, section = symbols[b"hal.flash.ram_mutate"]
    address &= ~1  # Thumb function symbol.
    begin = symbols[b"microzig_data_start"][0]
    end = symbols[b"microzig_data_end"][0]
    load = symbols[b"microzig_data_load_start"][0]
    require(info & 15 == 2 and size > 0, "missing MSC mutation function body")
    require(0x20000000 <= begin <= address < address + size <= end <= 0x20040000,
            "MSC mutation is outside startup-copied SRAM")
    require(sections[section][2] & 4, "MSC mutation section is not executable")
    storage_start = symbols[b"efr32_flash_storage_start"][0]
    storage_end = symbols[b"efr32_flash_storage_end"][0]
    require(0x08000000 < storage_start < storage_end <= 0x08180000 and
            storage_start % 8192 == storage_end % 8192 == 0,
            "storage is not a whole-page main-flash reservation")
    require(0x08000000 <= load and load + end - begin <= storage_start,
            "RAM data load extent is outside firmware flash")
    require(symbols[b"microzig_flash_end"][0] <= storage_start,
            "firmware flash overlaps storage")

    segments = [struct.unpack_from("<8I", elf, phoff + phsize * i) for i in range(phnum)]
    require(any(kind == 1 and va <= begin and end <= va + filesz and
                pa + begin - va == load
                for kind, _, va, pa, filesz, _, _, _ in segments),
            "RAM code is missing its flash load bytes")

    relocations = [s for s in sections if s[1] in (4, 9)]
    require(any(sections[s[7]][2] & 4 and s[5] for s in relocations),
            "link with relocations retained")
    start, start_size, _, _ = symbols[b"cortex_m.startup_logic._start"]
    start &= ~1
    data_load = [index for index, symbol in enumerate(struct.iter_unpack("<IIIBBH", section_bytes(table)))
                 if names[symbol[0]:names.index(0, symbol[0])] == b"microzig_data_load_start"]
    require(any(start <= target < start + start_size and info >> 8 in data_load
                for rel in relocations if rel[7] == symbols[b"cortex_m.startup_logic._start"][3]
                for target, info in (struct.unpack_from("<II", elf, offset)
                                     for offset in range(rel[4], rel[4] + rel[5], rel[9]))),
            "startup does not copy .data")
    # Intra-function Thumb branches and literal-pool loads are resolved by the
    # assembler. Any symbol reference escaping that body requires a relocation.
    for rel in relocations:
        if rel[7] != section:
            continue
        for offset in range(rel[4], rel[4] + rel[5], rel[9]):
            target, = struct.unpack_from("<I", elf, offset)
            require(not address <= target < address + size,
                    f"external reference in MSC mutation at 0x{target:x}")


if __name__ == "__main__":
    try:
        check(Path(sys.argv[1]))
    except (KeyError, ValueError, struct.error) as exc:
        sys.exit(f"MSC RAM placement: {exc}")
