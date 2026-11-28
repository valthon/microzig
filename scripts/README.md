# Scripts

Miscellaneous scripts to aid in development or debugging. Organized by use case.

## Firmware image comparison

Run `scripts/image_compare.sh BASE HEAD` with the repository's pinned Zig on
`PATH`, or set `ZIG` to its executable. The script builds the non-radio examples
in `examples/nordic/nrf5x` and `examples/espressif/esp` in detached worktrees with
`-Doptimize=ReleaseSmall`. It prints the SHA-256 verdict for each installed
firmware image. When an example installs both a board-format image and a debug
ELF, the script compares the board-format image.

The example tables must contain literal entries with literal names. Each
selector builds into an empty install directory. If overlapping selectors
install the same image, their hashes must agree.

The command fails for identical commits, failed builds, missing or differing
images, or an empty comparison. When adding a radio example, add its
`-Dexample` selector and the reason for its exclusion to the script.

## design_docs

`touched_docs.py BASE MERGED` lists the `docs/design/` docs whose `Covers:` paths a PR touches;
the Lint workflow writes the list to the job summary for reviewers. `test_touched_docs.sh` is its
scenario test.

## usb

Useful for sanity checking firmware that exposes a USB interface.
