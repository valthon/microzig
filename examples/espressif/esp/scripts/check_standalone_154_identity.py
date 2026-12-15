#!/usr/bin/env python3
"""Verify standalone 802.15.4 image identity against a chosen base (e.g. HEAD~1).

Build both revisions at the same source path and compare loadable ELF bytes
and flash payload bytes after verifying and accounting for ELF-derived fields.
The `test-standalone-154-identity` build step passes the examples to build and
the images to compare.
"""

import argparse
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import tempfile

APP_DESC_MAGIC = bytes.fromhex("3254cdab")
ELF_DIGEST_OFFSET = 144
DIGEST_SIZE = 32


def run(*args, cwd, env=None):
    subprocess.run(args, cwd=cwd, env=env, check=True)


def selectors(examples):
    """-Dexample matches by substring: skip a name another listed name already selects."""
    names = sorted(set(examples))
    return [name for name in names if not any(other != name and other in name for other in names)]


def clear_elf_digest(data, offset):
    start = offset + ELF_DIGEST_OFFSET
    data[start : start + DIGEST_SIZE] = bytes(DIGEST_SIZE)


def loadable_sections(path):
    data = path.read_bytes()
    if data[:6] != b"\x7fELF\x01\x01":
        raise ValueError(f"expected a little-endian ELF32 image: {path}")
    program_start, = struct.unpack_from("<I", data, 28)
    program_stride, program_count = struct.unpack_from("<2H", data, 42)

    loadable = []
    for index in range(program_count):
        header = program_start + index * program_stride
        kind, offset, vaddr, paddr, file_size, mem_size, flags, align = struct.unpack_from(
            "<8I", data, header
        )
        if kind == 1:
            loadable.append((vaddr, paddr, mem_size, flags, align, data[offset : offset + file_size]))
    if not loadable:
        raise ValueError(f"missing loadable sections: {path}")
    return loadable


def flash_payload(path, elf):
    data = bytearray(path.read_bytes())
    if data[0] != 0xE9 or data[23] not in (0, 1):
        raise ValueError(f"invalid ESP image header: {path}")
    offset = 24
    checksum = 0xEF
    descriptors = []
    for _ in range(data[1]):
        address, size = struct.unpack_from("<II", data, offset)
        offset += 8
        payload = data[offset : offset + size]
        if 0x42000000 <= address < 0x44000000 and payload.startswith(APP_DESC_MAGIC):
            if size < ELF_DIGEST_OFFSET + DIGEST_SIZE:
                raise ValueError(f"short flash application descriptor: {path}")
            descriptors.append(offset)
        for value in payload:
            checksum ^= value
        offset += size
    end = (offset + 16) & ~15
    digest_size = DIGEST_SIZE * data[23]
    if len(data) != end + digest_size or data[end - 1] != checksum:
        raise ValueError(f"invalid flash image length or checksum: {path}")
    if digest_size and hashlib.sha256(data[:end]).digest() != data[end:]:
        raise ValueError(f"invalid flash image footer digest: {path}")
    if len(descriptors) != 1:
        raise ValueError(f"expected one flash application descriptor: {path}")
    descriptor = descriptors[0]
    digest_start = descriptor + ELF_DIGEST_OFFSET
    if data[digest_start : digest_start + DIGEST_SIZE] != hashlib.sha256(elf.read_bytes()).digest():
        raise ValueError(f"embedded ELF SHA-256 does not match {elf}: {path}")
    clear_elf_digest(data, descriptor)
    # The verified checksum and footer digest are derived from the payload,
    # including the embedded ELF digest. Preserve the header and padding.
    return data[: end - 1]


def compare(images, base, candidate):
    """Returns the images either revision did not build, and the files that differ."""
    missing = [
        image for image in images
        if not all((directory / f"{image}{suffix}").is_file()
                   for directory in (base, candidate) for suffix in (".elf", ".bin"))
    ]
    differences = []
    for image in images:
        if image in missing:
            continue
        elf = image + ".elf"
        binary = image + ".bin"
        if loadable_sections(base / elf) != loadable_sections(candidate / elf):
            differences.append(elf)
        if flash_payload(base / binary, base / elf) != flash_payload(candidate / binary, candidate / elf):
            differences.append(binary)
    return missing, differences


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig", help="path to the pinned Zig compiler")
    parser.add_argument("--base", required=True, help="base Git revision (commit, branch or tag)")
    parser.add_argument("--tip", default="HEAD")
    parser.add_argument("--historical", help="also report differences at this earlier revision")
    parser.add_argument("--example", action="append", default=[], help="example name to build")
    parser.add_argument("--image", action="append", default=[], help="installed firmware name to compare")
    args = parser.parse_args()
    if not args.example or not args.image:
        parser.error("no standalone 802.15.4 image selected (does -Dexample match one?)")
    images = sorted(set(args.image))
    repo = Path(subprocess.check_output(
        ["git", "rev-parse", "--show-toplevel"], cwd=Path(__file__).resolve().parent, text=True
    ).strip())

    # In the scratch checkout HEAD follows each comparison. Resolve the
    # input refs against the original checkout before visiting any of them.
    revisions = {
        label: subprocess.check_output(
            ["git", "rev-parse", "--verify", f"{ref}^{{commit}}"], cwd=repo, text=True
        ).strip()
        for label, ref in (("base", args.base), ("historical", args.historical), ("tip", args.tip))
        if ref is not None
    }
    with tempfile.TemporaryDirectory(
        prefix="esp154-identity-", dir=os.environ.get("TMPDIR", "/var/tmp")
    ) as directory:
        scratch = Path(directory)
        source = scratch / "src"
        env = os.environ | {
            "TMPDIR": directory,
            "ZIG_LOCAL_CACHE_DIR": str(scratch / "cache"),
        }
        run("git", "worktree", "add", "--detach", "--quiet", source, revisions["base"], cwd=repo)
        try:
            results = {}
            for label, revision in revisions.items():
                print(f"{label}: building {revision}", flush=True)
                run("git", "checkout", "--detach", "--quiet", revision, cwd=source)
                prefix = scratch / label
                for selector in selectors(args.example):
                    run(args.zig, "build", "-Doptimize=ReleaseSmall", f"-Dexample={selector}",
                        "--prefix", prefix, cwd=source / "examples/espressif/esp", env=env)
                    print(f"{label} {selector}: exit 0", flush=True)
                results[label] = prefix / "firmware"
                if label != "base":
                    missing, differences = compare(images, results["base"], results[label])
                    print(f"{label}: standalone images: {' '.join(images)}", flush=True)
                    print(f"{label}: not built by both revisions: {missing}", flush=True)
                    print(f"{label}: differences: {differences}", flush=True)
                    if label == "tip" and (missing or differences):
                        return 1
        finally:
            run("git", "worktree", "remove", source, cwd=repo)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
