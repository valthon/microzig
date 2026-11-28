# Scripts

Miscellaneous scripts to aid in development or debugging. Organized by use case.

## Firmware image comparison

Run `scripts/image_compare.sh BASE HEAD` with the repository's pinned Zig on
`PATH`, or set `ZIG` to its executable. The script runs the full
`zig build -Doptimize=ReleaseSmall` in `examples/nordic/nrf5x` and
`examples/espressif/esp` at both commits. Each build installs into a fresh
directory. The script compares the SHA-256 of installed firmware files by name,
including ELF files, and prints a reason for each skipped radio image.

The command fails for identical commits, failed builds, missing or differing
images, or an empty comparison. When adding a radio example, add its
installed filename pattern and the reason for its exclusion to the script.

## design_docs

`touched_docs.py BASE MERGED` lists the `docs/design/` docs whose `Covers:` paths a PR touches;
the Lint workflow writes the list to the job summary for reviewers. `test_touched_docs.sh` is its
scenario test.

## usb

Useful for sanity checking firmware that exposes a USB interface.
