# CH32V203 UF2 loader

Covers: port/wch/ch32v/uf2_loader/, port/wch/ch32v/src/boards/uf2_loader.zig, port/wch/ch32v/src/boards/QTPY_CH32V203_UF2.zig, examples/wch/ch32v/src/uf2_selftest.zig

## Purpose

A small resident loader for CH32V203 boards whose only USB port is the USBD peripheral, such as
the QT Py CH32V203. The chip's ROM bootloader starts only when BOOT0 is held during a reset, so
replacing an image needs a person. With the loader, a host replaces the image over USB, on
command and after a crash or hang, and nobody touches the board.

The loader shows a USB drive and programs the UF2 file copied to it. It is opt-in: the ordinary
board targets still link at the start of flash and know nothing about it. It is meant for boards
that stay attached to a host: an image that no host talks to for its `Guard` limit gives way to
the loader, and starts again on an eject or a power cycle. The loader does not
authenticate images, run them from SRAM, or update itself. The ROM bootloader stays the way to
install, replace or remove it, so the loader never writes the option bytes or its own pages.
Replacing it without BOOT0 is the job of a separate updater image, `ch32v203_uf2_update.uf2`:
[CH32V203 UF2 loader update](ch32v203-uf2-loader-update.md).

## Code map

- `port/wch/ch32v/uf2_loader/`: the loader, derived from
  [wch-uf2](https://github.com/ArcaneNibble/wch-uf2) (0BSD).
  - `policy.c:boot_decide`: which of loader, image, or double-tap wait a reset leads to.
  - `upload.c:upload_sector`: the upload session: which block is written, held back or refused.
  - `usb.c:usb_run`: polled USBD, mass storage and the synthesized FAT16 volume.
  - `startup.S`, `boot.c`: reset entry, boot decision, jump to the image.
  - `flash.c`: flash programming, the watchdog start and the software reset, shared with the
    [loader update](ch32v203-uf2-loader-update.md).
  - `info.h`: the version and the info record that `loader.ld` places in the last 32 bytes.
  - `emulate.py`: runs the linked loader against a model of the chip and of a USB host.
- `port/wch/ch32v/src/boards/uf2_loader.zig`: the image's side: `Guard`, which feeds the
  watchdog and carries out the host's request, `reboot_to_loader` and `continue_after_reset`.
- `port/wch/ch32v/build.zig`: builds the loader, and defines the board target `qtpy_ch32v203_uf2`,
  the QT Py linked behind it.
- `examples/wch/ch32v/src/uf2_selftest.zig`: an image that takes every way back to the loader on command.

## Contract between loader and image

| Item | Value |
| --- | --- |
| Loader | flash offset 0, 8 KiB |
| Image | linked at 0x00002000, in the boot alias of flash as the ordinary targets are. 216 KiB, of which the first 24 KiB lie in the zero-wait area |
| File | UF2, family `0x699b62ec`, 256-byte payloads. Block addresses may use the alias or 0x08000000. They ascend with the block numbers, as tools write them, and may leave pages out |
| Watchdog | the loader starts the IWDG at its longest timeout before it jumps. The image feeds it only through `Guard`. It also runs in stop and standby (RM §7.2.1), so an image that sleeps past the timeout wakes up in the loader |
| Host command | the image offers a byte channel, normally its CDC port. The line `uf2`, or closing the port at 1200 baud, returns to the loader. The CDC driver counts each close made at 1200 baud since the image started ([Close record](usb-device.md#close-record)), so the close counts although it re-enumerates the device, whatever closes or reopens follow it, and whatever the image was doing when it came; `Guard` acts on it at its first poll under the next configuration. Any received byte counts as hearing from the host, so a host that only listens sends a newline now and then |
| `BKP_DATAR10` | request, read and cleared by the loader at every reset |
| `BKP_DATAR9` | starts since the image last heard from the host. The loader counts, `Guard` clears. An image must not use registers 9 and 10 for anything else, as `selftest_retained.zig` does on the ordinary targets |
| `BKP_DATAR8` | the resume count of the [loader update](ch32v203-uf2-loader-update.md): the updater writes it and clears it, so a value an image keeps there does not survive an update. The loader itself does not touch it |
| Reset flags | cleared by the loader at every reset, except on request `0x4170`. `Guard.init` keeps a copy in `cause` and clears them |
| Tamper event | cleared and disabled by the loader at every reset, since it erases and locks the backup registers. The image leaves the tamper input off |
| SRAM | on the way to the image, the loader uses only its stack at the top of SRAM. In loader mode SRAM contents are lost |

| Request | Written by | Effect at the next reset |
| --- | --- | --- |
| `0x624c` | image (`reboot_to_loader`, which `Guard` calls on a host command and when its limit ends), or the loader while it waits for a second tap | loader |
| `0x4170` | image (`continue_after_reset`) | image, even after an IWDG reset, with the reset flags kept |
| `0x7055` | loader, after an upload or an eject | image, start count cleared |

The host copies a file and waits for the image to enumerate. While the drive is still there, or comes
back, the image was not complete and the host copies the file again.

## Invariants

- The image area counts as empty while its first word reads as erased flash. The loader erases that page before it
  programs any other page of a new image and programs it last, once every other block of the file has been
  programmed and read back. An interrupted upload therefore leaves an empty image area. Only a reset or power loss
  within the few milliseconds of erasing or programming that page can leave a partly written one; it starts,
  and the watchdog returns to the loader.
- A block outside the image area fails the write and is never counted, so a file linked for another address,
  such as an ordinary QT Py image, never starts. Its later blocks do have addresses in the image area, but
  fewer than their number of pages into it, and are refused for that. The file does not cost the board the image it has,
  whatever order it arrives in, unless it leaves out 8 KiB of flash or more.
- An image that crashes, hangs or never starts stops feeding the IWDG, and an IWDG reset leads to the loader.
- An image that keeps resetting itself (a WWDG expiry, a lock-up reset, a software reset) also stops the IWDG each
  time. After the fourth start in a row without a word from the host, the next reset leads to the loader,
  whatever the request `0x4170` says. Power-on resets count too, so that an image that browns the board
  out does not escape; the count is lost only when the backup domain loses power, and an image that does that on every start needs a person.
- Only `Guard` feeds the watchdog, and only `Guard` clears the start count. It does both on what the host sends
  through the command channel, so an image cannot feed without also serving the command. A frame, a bus reset or
  a configured device does not count: they do not show that the command path works. After the
  image's limit without a byte from the host, `Guard` resets into the loader. Its request replaces a pending
  `0x4170`, so an image that announces every reset does not start again. The limit is at most one hour, checked at compile
  time. It runs on HAL time, so an image without a time base does not compile.
- The loader never starts an image unless the IWDG accepted its timeout. If the LSI does not start, it stays in
  loader mode without a watchdog.
- Otherwise the loader itself runs under the IWDG and applies the same rule to itself: it feeds on a bus reset
  and on each control request or mass storage command it handles, and in between for at most 10 minutes
  while configured. A loader the host lost attaches again after the watchdog reset.
- Every page is erased, programmed and compared with the received data. A mismatch fails the USB
  write.

## Design tables

### Phases

| Phase | Hardware doing | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- |
| `decide` | HSI 8 MHz, USB off, IWDG off | any system reset with BOOT0 low | `boot_decide` | loader |
| `tap_wait` | SysTick runs for 500 ms, request register holds `0x624c` | NRST reset without a request | timeout: request cleared, `image`. NRST again: `decide` finds the request | loader, or the button |
| `loader_idle` | IWDG on, PLL 96 MHz, USB detached for 20 ms, then attached and not configured | empty image, request, IWDG reset, start count, second tap | host configures: `loader_ready`. Watchdog expiry: `decide`, then back here | host |
| `loader_ready` | serves mass storage | SET_CONFIGURATION(1) | bus reset or SET_CONFIGURATION(0): `loader_idle`. Complete upload or eject: `leaving` | host |
| `leaving` | attached for 50 ms, then detached for 20 ms | final status collected by the host, or 1 s after the last block if the host never does | software reset with `0x7055`, once the flash controller is idle | loader |
| `image` | IWDG on, all else in reset state except LSI | request, any other reset | any reset | image |

### Ownership

The loader polls and enables no interrupt, so every field has one writer at a time.

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| request register | image, loader | loader | separated by a reset |
| start count | loader, `Guard` | loader | separated by a reset |
| upload session, sector buffer | loader main loop | loader main loop | none |
| packet memory, per endpoint and direction | main loop for IN while it is NAK or STALL, USBD for OUT while it is ACK | the other | endpoint status |
| endpoint register | main loop, and USBD while a direction is ACK | both | status and toggle bits flip on a written 1, transfer flags clear on a written 0. The loop writes the value that changes nothing for whatever it has not just handled |

### Boot decision

First match wins. Every row clears the request; `tap_wait` then sets its own.

| Condition | Result |
| --- | --- |
| first image word is erased | loader |
| request `0x624c` | loader |
| request `0x7055` | image, start count 1 |
| start count is 4 or more | loader |
| request `0x4170` | image, reset flags kept |
| `IWDGRSTF` | loader |
| `PINRSTF` without `SFTRSTF`, `PORRSTF`, `WWDGRSTF` or `LPWRRSTF` | `tap_wait`, then image |
| otherwise | image |

Every start of the image adds one to the start count, and entering the loader clears it. The loader clears the
reset flags except where the table keeps them, and there `Guard.init` clears them, so a
stale flag cannot decide a later reset.

### USB events × phases of the loader

| Event | `loader_idle` | `loader_ready` | `leaving` | Cleared |
| --- | --- | --- | --- | --- |
| bus reset | endpoint 0 ready, feed | same, back to `loader_idle`; a partly received sector is dropped, the upload session stays | not handled | with the interrupt status, after handling |
| suspend | USBD in low power until wakeup, not fed: the watchdog attaches again | USBD in low power, fed until the 10 minutes end | not handled | same |
| SETUP | handled, feed | handled, feed; mass storage reset and SET_CONFIGURATION restart the command state | not handled | correct-transfer flag, by the endpoint write |
| endpoint 0 IN done | next packet of the read, or ready for the next SETUP | same | not handled | same, only the IN flag |
| endpoint 0 status OUT | ends the control read, even before all its data was sent | same | not handled | same |
| bulk OUT | impossible, endpoint off | command, or data of the write in progress. Anything else while a command is expected is dropped | not handled | same |
| bulk IN done | impossible | next packet, status, or ready for the next command | impossible | same |

A failed write keeps taking the data of its command, then reports status 1 with sense key 3
(medium error).

### Upload events × session state

The session holds the block total, one bit per block, and the first page in SRAM.

| Event | no session | receiving | complete |
| --- | --- | --- | --- |
| sector without UF2 magic, family or main-flash flag | ignored, write succeeds | same | same |
| block with a payload other than 256 bytes, or a bad total, number or address | write fails, nothing counted | same | ignored |
| valid block, not counted yet | start a session: erase the first page | program and verify, or hold back the first page; count it | ignored |
| block 0, already counted | n/a | a new copy began: start a new session with this block | ignored |
| other block already counted, same content | n/a | ignored, write succeeds | ignored |
| other block already counted, other content | n/a | write fails, session dropped | ignored |
| valid block with another total | n/a | start a new session with this block | ignored |
| last missing block | program the first page, `complete` | same | n/a |
| all blocks counted, none for the first page | write fails, session dropped | same | n/a |
| program or erase mismatch | write fails, block not counted | same | n/a |
| mismatch in the first page at the end | n/a | erase it again, write fails, session dropped. If the page cannot be erased either, it may start, and the watchdog returns to the loader | n/a |
| 60 s without a valid block | n/a | session dropped | n/a |
| reset or power loss | nothing | image area stays empty, except during the first page's own erase or programming | `leaving` or the power cycle starts the image |

UF2 has no file identity, so the session tells copies apart by block 0, the block total and the 60 s. That is enough
for a host that writes a file from its start. A host that reorders the blocks of a file gets two limits:

- Two different files of the same length can mix if the first copy breaks off and the second follows within 60 s.
- Block 0 written again after other blocks starts over, and the copy does not complete. The drive stays, and the
  host copies the file again.

### Entry points × state (image side)

| Call | before the first word from the host | host heard within the limit | limit passed | backup registers locked by a tamper event |
| --- | --- | --- | --- | --- |
| `Guard.poll`, nothing heard | feeds; the limit runs from the first call | feeds | as `reboot_to_loader` | feeds, or as `reboot_to_loader`, as in the other columns |
| `Guard.poll`, host heard | clears the start count, feeds | same | same | as above |
| `Guard.poll`, loader requested | as `reboot_to_loader` | same | same | same |
| `reboot_to_loader` | request, software reset | same | same | stops with interrupts off; the watchdog resets into the loader |
| `continue_after_reset` | request only | same | same | error |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| IWDG timeout, divider 256, reload 4095 | 26 s nominal, 17.4 to 42 s over the LSI range | CH32FV2x_V3xRM §7.2.1, §7.3; CH32V203DS0 LSI characteristics, as `hals/lsi.zig` | contract: poll `Guard` at least every 10 s; time for a host to configure the loader |
| LSI start-up and register update | 10 ms threshold, tried ten times, then no image is started | as `hals/watchdog.zig` | watchdog start |
| `Guard` limit | chosen by the image, 10 minutes by default | design choice | an image that polls `Guard` but has dead USB is back in the loader when the limit ends, or one IWDG timeout later if a tamper event has locked the backup registers |
| Four unconfirmed starts | at most four times the sum of the limit and one IWDG timeout | design choice | recovery of an image that sets `0x4170` at every start and hangs or resets before its limit ends |
| Detach | 20 ms, a host needs at most 2 ms | USB 2.0 Table 7-13, TDDIS; as `hals/usbd.zig` | `usb_run`, `leaving` |
| Double-tap window | 500 ms at HSI 8 MHz | wch-uf2 | `tap_wait` |
| Flash clock during programming | HCLK 96 MHz, limit 120 MHz with `SCKMOD` 0 | CH32FV2x_V3xRM §32, as `hals/flash.zig` | `usb_run` |
| Reset wait | at least 160 s at 96 MHz: ten times the updater's 16 s operation bound, in polls of at least 3 cycles | design choice | `leaving`; the IWDG ends a longer wait first |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| UF2, file format | a sector without the three magic words is not data for the loader | `sectors that are not UF2 blocks are ignored` |
| UF2, family ID | blocks for another family, and blocks not for main flash, are skipped | `blocks for another family are ignored` |
| UF2, block order | blocks may arrive in any order and more than once | `any order and repeats` |
| USB MSC BOT 1.0 §3.1, §3.2 | mass storage reset and GET MAX LUN are answered | loader emulation test |
| USB MSC BOT 1.0 §5.2, §6.7.2 | never send more than the host asked for, and report what is missing | loader emulation test |
| USB MSC BOT 1.0 §5.2 | a failed write reports CSW status 1 | loader emulation test |
| RM §32.4.3, §32.5.6 | each erase and program ends with `BSY` and `WRBSY` clear and `EOP` or `WRPRTERR` set, and no software reset comes while an operation runs | `test_upload_waits_for_each_command_to_end`, `test_leave_waits_for_the_controller`, `test_reset_wait_patched_out`, `test_reset_wait_is_bounded` in `emulate.py`; the `flash.c` host tests |

## No reset while the flash controller is busy

On a QT Py CH32V203, a software reset issued right after a fast page program's `PGSTRT` has left the board off the
bus: D+ not pulled up, and no way back but a power cycle. The reset button did not end that state, and the button
and an IWDG expiry are both system resets (RM §3.2.2), so no watchdog, started by the loader or by the `IWDG_SW`
option byte, can be relied on to end it. A power reset (RM §3.2.1) did.

The rule: neither the loader nor its [updater](ch32v203-uf2-loader-update.md) issues a software reset while the flash
controller is busy. Each reset goes through `flash.c:flash_reset`, or in `update_trap` through the same steps in
registers, which turn interrupts off and then poll
`FLASH_STATR` until `BSY` and `WRBSY` are clear (RM §32.4.3) and, if `flash.c` launched a command (`STRT` or
`PGSTRT`) that it has not seen end, until that command has set `EOP` or `WRPRTERR`: right after the launch `BSY` may
not show yet (RM §32.5.6), so the busy flags alone would let a reset through. `flash_launched` records such a
command. It is set before each launch and cleared by the wait that ends each erase and program, which also needs the
terminal flag, so an operation has ended before the next write to the controller as well. Nothing zeroes the
loader's or the updater's RAM, so `usb_run` and both updater entries clear it first.

| Reset site | Clock | What the wait can find |
| --- | --- | --- |
| loader `leave`, after an upload or an eject (`reset_with_request`) | 96 MHz | an idle controller: the loader's operations have no deadline and end before `leave` |
| updater `update_main`, after `finish` or `refuse`, and on a stop without the IWDG | HSI 8 MHz | after an operation that reached its deadline, that operation still running |
| updater `update_trap`, on an exception without the IWDG | HSI 8 MHz | the operation the exception interrupted. The trap has no stack, so it runs the same steps in registers |

The wait counts polls, not time, so the trap needs neither SysTick nor a stack. Its bound, `flash_reset_kilopolls`,
is ten times the longest flash budget in this code, the updater's 16 s bound on one operation, at the image's clock,
with each poll taking at least 3 cycles: a load, a test and a branch. That is at least 160 s in either image. A
controller still busy then is outside every time the datasheet gives (DS Table 4-17), and the reset follows anyway:
waiting longer would leave the board stopped just the same. Where the IWDG runs, it ends a longer wait first. The
launch is marked before `STRT` or `PGSTRT` is written, so an exception between the two leaves a mark with no
operation behind it: the trap then waits out the whole bound before it resets.

What the rule cannot cover: an IWDG or WWDG expiry, a brown-out, NRST or a power cut during an operation. The
software deadline ends the code's wait, not the operation. An operation still running at its deadline, far outside
the datasheet's times, keeps running while the code gives up; the IWDG, no longer fed, can then expire inside it,
and the reset wait cannot prevent that. Otherwise the IWDG's shortest timeout is far longer than any operation, so
an expiry falls inside one only if the code erases or programs at the end of a timeout it failed to feed.


## Prior art

- wch-uf2: USBD handling, the synthesized volume and page programming are reused. It has no
  watchdog, starts whatever is in flash after an interrupted upload, checks the button before the request, and
  keeps its state in USB packet memory so that it can load into SRAM and fit 4 KiB with WCH's compiler.
  This loader drops SRAM images, uses SRAM and a stack, and builds with Zig's C compiler, which needs
  the 8 KiB.
- `port/nordic/nrf5x/src/boards/adafruit_uf2.zig`: the same image-side duties on the nRF52840.
  There the image must arm the watchdog; here the loader does, so an image that never starts is covered.
- `port/wch/ch32v/src/hals/watchdog.zig` and `flash.zig`: register order for the IWDG and
  for page programming.

## Installation

The visit that installs the loader checks it before it ends:

1. Read the option bytes with the ROM tool: read protection off, no write protection. With read protection on, the
   first pages are write-protected (RM §32.6) and no upload can work.
2. Flash the loader, then copy `uf2_selftest` to its drive. Code left over from an older image can start first; the
   watchdog ends it.
3. Return to the loader on command, upload an image, and return through the watchdog.

## Shared patterns

- [WCH CH32V ADC, timers, flash, watchdogs, RTC and CAN](ch32v-peripherals.md): watchdog, backup register and flash rules.
- [CH32V startup and time base](ch32v-startup.md): the image's startup is the ordinary one.

## Evidence

- Boot decision and upload session: host tests in `port/wch/ch32v/uf2_loader/tests.zig`.
- The linked loader, with uploads, failures and every boot path: `emulate.py`, run by
  `zig build emulate`. Its flash model can delay `BSY` after a launch, hold `WRBSY` after a buffer write, sets `EOP`
  when an operation ends, and fails a test on a software reset while an operation runs.
- Return paths on the board: `uf2_selftest` on the QT Py CH32V203.

## Open questions

- The core keeps polling while the bus is suspended, so the board draws more than the 2.5 mA that USB allows then.
- An image linked with the flash driver must fit the 24 KiB of zero-wait flash behind the loader.
