# Scripts

Miscellaneous scripts to aid in development or debugging. Organized by use case.

## Firmware image comparison

Run `scripts/image_compare.sh BASE HEAD` with the repository's pinned Zig on
`PATH`, or set `ZIG` to its executable. The script runs the full
`zig build -Doptimize=ReleaseSmall` in `examples/nordic/nrf5x` and
`examples/espressif/esp` at both commits. Each build installs into a fresh
directory, and both commits build in a local cache of their own, so a
`ZIG_LOCAL_CACHE_DIR` shared with other builds is neither used nor changed.
The script compares the SHA-256 of installed firmware files by name
and prints a reason for each skipped radio image. ELF files are compared after
`llvm-objcopy --strip-all` (set `LLVM_OBJCOPY` if it is not on `PATH`), so a
change that only moves debug information or symbols does not count; the flashed
images are compared whole.

An ESP app image embeds the SHA-256 of its whole ELF, so a change to a source file shared
with other chips moves debug line information and changes every ESP `.bin` that uses the
file, though no flashed instruction changed. With `IMAGE_COMPARE_ESP_ELF_HASH=ignore`, ESP
`.bin` files are compared with that hash and the checksum and digest over it cleared
(`esp_image_strip_elf_hash.py`); every other byte still has to match. Direct-boot and
flashless images carry no ELF hash and are compared whole either way.

The command fails for identical commits, failed builds, missing or differing
images, or an empty comparison. When adding a radio example, add its
installed filename pattern and the reason for its exclusion to the script.

## ci

`select_ports.py BASE HEAD` prints the ports the Ports workflow builds for a change, worked out
from the build files. `test_select_ports.py` is its test; the workflow runs it first.

`fetch_packages.py fetch [DIR...]` downloads every external package those package directories can
need, lazy ones included, into the global Zig cache. The Dependencies workflow runs it and saves the
result for the builds. `test_fetch_packages.py` is its test.

## design_docs

`touched_docs.py BASE MERGED` lists the `docs/design/` docs whose `Covers:` paths a PR touches;
the Lint workflow writes the list to the job summary for reviewers. `test_touched_docs.sh` is its
scenario test.

## usb

Useful for sanity checking firmware that exposes a USB interface.

## IEEE 802.15.4 sniffer

[Install and use the MicroZig sniffer](ieee802154_sniffer/README.md) to
capture in Wireshark or write a pcapng file from the command line.
Run the host tests with `python3 -m unittest discover -s scripts/ieee802154_sniffer -v`.
