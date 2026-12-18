#!/usr/bin/env python3
"""Write a copy of an ESP app image with the bytes that depend on the whole ELF cleared.

An ESP-IDF app image embeds the SHA-256 of its ELF (esp_app_desc_t.app_elf_sha256), and the
image checksum and appended digest cover that field. The ELF hash changes with debug
information alone, so image_compare.sh uses this copy to compare what is flashed apart from it:
every segment byte except the hash field, and the header. The checksum and digest are checked
before they are cleared, so a corrupt image fails instead of comparing equal.

An image without an app descriptor (direct-boot and flashless images) embeds no ELF hash and
is copied unchanged.

Usage: esp_image_strip_elf_hash.py IN OUT
"""

import hashlib
import struct
import sys

IMAGE_MAGIC = 0xE9
HEADER_LEN = 24  # esp_image_header_t
SEGMENT_HEADER_LEN = 8  # esp_image_segment_header_t
APP_DESC_MAGIC = 0xABCD5432
APP_ELF_SHA256_OFFSET = 0x90  # esp_app_desc_t.app_elf_sha256
DIGEST_LEN = 32
CHECKSUM_SEED = 0xEF  # esptool ESP_CHECKSUM_MAGIC


def strip(image: bytearray) -> bytearray:
    if len(image) == 0 or image[0] != IMAGE_MAGIC:
        return image  # a direct-boot image: no ESP image header, no ELF hash
    if len(image) < HEADER_LEN:
        raise ValueError(f"image is {len(image)} bytes, shorter than the ESP image header")
    segment_count = image[1]
    hash_appended = image[23]
    offset = HEADER_LEN
    first_data = None
    segments = []
    for _ in range(segment_count):
        if offset + SEGMENT_HEADER_LEN > len(image):
            raise ValueError("segment header past the end of the image")
        _, length = struct.unpack_from("<II", image, offset)
        offset += SEGMENT_HEADER_LEN
        if first_data is None:
            first_data = offset
        segments.append((offset, length))
        offset += length
        if offset > len(image):
            raise ValueError("segment past the end of the image")
    if first_data is None:
        raise ValueError("image has no segments")

    # The app descriptor opens the first segment (esp_app_format.h).
    first_length = segments[0][1]
    if first_length < 4 or struct.unpack_from("<I", image, first_data)[0] != APP_DESC_MAGIC:
        return image  # no app descriptor, so no ELF hash
    if first_length < APP_ELF_SHA256_OFFSET + DIGEST_LEN:
        raise ValueError(f"first segment is {first_length} bytes, too short for the app descriptor's ELF hash")

    # The checksum byte ends the 16-byte padded block after the segments (esptool
    # BaseFirmwareImage.append_checksum); the SHA-256 digest follows it when appended.
    checksum = offset + (15 - offset % 16)
    end = checksum + 1 + (DIGEST_LEN if hash_appended else 0)
    if end != len(image):
        raise ValueError(f"image is {len(image)} bytes, its layout ends at {end}")

    # Check what is about to be cleared, so a corrupt checksum or digest still
    # makes the comparison fail: the XOR of every segment data byte seeded with
    # 0xEF, and the SHA-256 of everything before the digest.
    expected = CHECKSUM_SEED
    for start, length in segments:
        for byte in image[start : start + length]:
            expected ^= byte
    if image[checksum] != expected:
        raise ValueError(f"checksum byte is {image[checksum]:#04x}, the segments give {expected:#04x}")
    if hash_appended and hashlib.sha256(image[: checksum + 1]).digest() != bytes(image[checksum + 1 : end]):
        raise ValueError("appended SHA-256 digest does not match the image")

    field = first_data + APP_ELF_SHA256_OFFSET
    image[field : field + DIGEST_LEN] = bytes(DIGEST_LEN)
    image[checksum:end] = bytes(end - checksum)
    return image


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    with open(sys.argv[1], "rb") as f:
        image = bytearray(f.read())
    try:
        stripped = strip(image)
    except ValueError as err:
        print(f"{sys.argv[1]}: {err}", file=sys.stderr)
        return 1
    with open(sys.argv[2], "wb") as f:
        f.write(stripped)
    return 0


if __name__ == "__main__":
    sys.exit(main())
