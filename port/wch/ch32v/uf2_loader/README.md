# UF2 loader for the CH32V203

A resident loader for boards whose USB port is the USBD peripheral, written for the
[Adafruit QT Py CH32V203](https://learn.adafruit.com/adafruit-qt-py-ch32v203). It replaces the
firmware over USB without a press of BOOT, on command and after a crash or hang.
[The design document](../../../../docs/design/ch32v203-uf2-loader.md) has the contract
with the image and the recovery rules.

Derived from [wch-uf2](https://github.com/ArcaneNibble/wch-uf2) at commit
`81b5955ab71355d6b54a87f33d205f4ed3aea1f3`, under the 0BSD license in [LICENSE](LICENSE).

## Build and install

`zig build` in `port/wch/ch32v` writes `zig-out/bin/ch32v203_uf2_loader.elf`. The
`qtpy_ch32v203_uf2_selftest` example installs the same file next to its own.

Install it once with the chip's ROM bootloader: hold BOOT while plugging in the board, then
flash the ELF with [wchisp](https://github.com/ch32-rs/wchisp). The ROM bootloader stays the
way to replace or remove the loader, and to rescue a board. Flash read protection must be off, since it
write-protects the first pages.

The board then shows a USB drive, `QTPY203BOOT`. Code left over from an earlier image can start first; the
watchdog ends it within 42 seconds.

## Update the loader

`zig build` also writes `zig-out/bin/ch32v203_uf2_update.uf2`, an image that carries the loader of
the same build. Copy it to the drive: it checks the board, rewrites the loader in place and leaves
the new one in loader mode with an empty image area. `INFO_UF2.TXT` on the drive names the
version. The update refuses a board with flash protection set or a loader for another board, and
then leaves the old loader as it was.
[The update's design document](../../../../docs/design/ch32v203-uf2-loader-update.md) has the
order of the writes and the two short windows in which a power cut needs BOOT0 and the ROM
bootloader to recover.

## Build an image for it

Use the board target `qtpy_ch32v203_uf2` in place of `qtpy_ch32v203`. It links the image
behind the loader, and its firmware format is UF2. The image must keep a `Guard` polled:

```zig
const uf2_loader = microzig.board.uf2_loader;

var guard: uf2_loader.Guard(.{}) = .init();
while (true) {
    usb_device.poll(false, &controller);
    // `received` holds every byte the CDC port delivered since the last poll.
    guard.poll(.{ .received = received, .port = port });
}
```

`examples/wch/ch32v/src/uf2_selftest.zig` is a complete image.

## Return to the loader

| Way | Works when |
| --- | --- |
| send the line `uf2` to the CDC port, after an empty line to end what came before | the image runs |
| open the CDC port at 1200 baud and close it | the image runs |
| `uf2_loader.reboot_to_loader()` | the image calls it |
| nothing: the watchdog resets the board | the image hangs, crashes, or keeps resetting itself |
| nothing: the image's host limit passes, 10 minutes by default | no byte arrives from the host |
| press reset twice within half a second | always |

Load a UF2 file with [`uf2-upload`](../../../../tools/uf2/README.md#load-a-uf2-file-onto-a-board) or copy it to the
drive, and the new image starts. If the drive is still there or comes back, the
image is not complete or does not run: copy it again. Ejecting the drive starts the
image that is in flash.

## Tests

`zig build test` in `port/wch/ch32v` runs the boot decision, the upload session, the flash
sequences and the updater on the host. `zig build emulate` runs the linked loader and its updater
in `emulate.py`, against a model of the chip and of a USB host; it needs Python 3 with
`unicorn`.
