"""Verify that two ESP application images differ only in ELF hash metadata."""

import hashlib
import struct
import sys
from pathlib import Path


def verify(data, elf_digest):
    if len(data) < 24 or data[0] != 0xE9:
        raise ValueError("no ESP application image header")
    offset = 24
    checksum = 0xEF
    elf_hash = None
    for _ in range(data[1]):
        addr, size = struct.unpack_from("<II", data, offset)
        offset += 8
        segment = data[offset : offset + size]
        if len(segment) != size:
            raise ValueError("truncated segment")
        for byte in segment:
            checksum ^= byte
        if addr and segment.startswith(b"\x32\x54\xcd\xab"):
            if elf_hash is not None or size < 176:
                raise ValueError("invalid ESP application descriptor")
            elf_hash = offset + 144
        offset += size
    end = (offset + 16) & ~15
    if end > len(data) or data[end - 1] != checksum:
        raise ValueError("invalid ESP segment checksum")
    digest_len = 32 if data[23] else 0
    if len(data) != end + digest_len:
        raise ValueError("unexpected image size")
    if digest_len and data[end:] != hashlib.sha256(data[:end]).digest():
        raise ValueError("invalid ESP image digest")
    if elf_hash is None or elf_hash + 32 > end - 1:
        raise ValueError("missing ESP application descriptor")
    if data[elf_hash : elf_hash + 32] != elf_digest:
        raise ValueError("embedded ELF hash does not match the installed ELF")
    return data[:elf_hash] + data[elf_hash + 32 : end - 1]


try:
    first, second = [
        verify(path.read_bytes(), hashlib.sha256(path.with_suffix(".elf").read_bytes()).digest())
        for path in map(Path, sys.argv[1:])
    ]
except (OSError, ValueError, struct.error) as exc:
    sys.exit(str(exc))
if first != second:
    sys.exit("ESP application images differ outside the ELF hash and dependent metadata")
