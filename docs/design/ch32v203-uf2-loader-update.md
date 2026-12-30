# CH32V203 UF2 loader update

Covers: port/wch/ch32v/uf2_loader/update/, port/wch/ch32v/uf2_loader/flash.c, port/wch/ch32v/uf2_loader/info.h, port/wch/ch32v/uf2_loader/loader.ld, port/wch/ch32v/uf2_loader/usb.c, port/wch/ch32v/uf2_loader/emulate.py, port/wch/ch32v/uf2_loader/tests.zig, port/wch/ch32v/build.zig

Status: implemented; host-tested and run in the emulator, not yet on a board.

Sources: "RM" is the CH32FV2x_V3x reference manual V2.5, "DS" the CH32V203 datasheet V2.7.

## Purpose

An image that replaces the [UF2 loader](ch32v203-uf2-loader.md) of a QT Py CH32V203
(CH32V203G6) in place, so that a new loader can be installed by copying a UF2 file to the
loader's drive instead of with BOOT0 and the ROM tool. The updater carries the new loader,
refuses a board it cannot update safely, and orders its flash writes so that a power cut or reset
at any point leaves either a working loader or one of the named BOOT0-only states below. Those
states come from two windows on page 0, each of at most three attempts of one page erase and one
page program, and from a bounded number of resumes that never finish.

The loader itself still never writes its own pages or the option bytes; the updater does the
first and never the second. The updater does not authenticate the loader it installs, change
protection, or update anything but the loader's 8 KiB.

## Code map

- `port/wch/ch32v/uf2_loader/update/`: the updater, a bare C image linked behind the loader at
  0x00002000 like any image.
  - `entry.S`: `update_start` in the image's first page, which holds nothing but a jump; the
    fixed resume entry `update_resume` at 0x00002100; `update_trap` on a 1 KiB boundary, for
    the reason `startup.S` gives for the loader's trap, with the reset wait of `flash_reset`
    in registers.
  - `stub.S`: the page-0 stub, carried as data; it uses absolute addresses only, so it runs at
    address 0.
  - `check.c:update_check`: the refuse decision, a pure function of register values and
    flash contents, host-tested like `policy.c:boot_decide`.
  - `update.c:update_run`: the write sequence, for both entries, over the hardware that
    `update.h` declares.
  - `hw.c`: that hardware on the chip: step 0 of the Sequence, the PVD reading, the resume count,
    the IWDG feed, and the reset or wait each run ends in.
  - `payload.S`: the new loader, 8 KiB, by `.incbin`; the build writes its CRC32 into a
    generated header.
  - `update.ld`: places the entry page, the resume entry and the trap, and asserts that
    nothing lies past the zero-wait area.
  - `pack.zig`: the build's host tool; writes the payload's CRC32 header and the UF2 file.
- `port/wch/ch32v/uf2_loader/flash.c`: `flash_erase`, `flash_program`, `flash_matches` and
  `watchdog_start`, moved out of `boot.c` so that loader and updater run the same sequences,
  and `flash_reset`, the software reset of both. Each erase and program starts by waiting for
  the controller to be idle (RM §32.5.6, §32.5.7 step 3) and ends with the same wait, which
  needs the command's `EOP` or `WRPRTERR` as well as `BSY` clear; every wait in it takes one
  deadline for the whole operation; the loader passes none and keeps waiting without a bound.
- `port/wch/ch32v/uf2_loader/info.h`: the loader's info record; `loader.ld` places it.
- `port/wch/ch32v/uf2_loader/loader.ld`: fills every unused byte of the 8 KiB, alignment gaps
  included, with erased flash, so the ELF, its binary and the payload hold the same 8 KiB. The
  fill is `FILL(0x39e339e3)`, with a comment saying why: LLD writes a fill value most significant
  byte first, so the bytes are `39 e3 39 e3`, which erased flash holds (even byte 0x39, odd byte
  0xe3, RM §32.5.7) and which read as the word `0xe339e339`. `FILL(0xe339e339)` would write
  `e3 39 e3 39`. LLD starts the pattern again at each gap, so every input section ends on an even
  address: code comes in 2-byte units, and `usb.c` pads its text files to an even size.
- `port/wch/ch32v/build.zig:add_uf2_updater`: links the updater around the loader built in the
  same graph and installs `ch32v203_uf2_update.uf2`. `zig build emulate` runs `emulate.py` with
  the loader, the updater, the loader linked with its symbols kept, and a stand-in for an older
  loader: the loader with `standin.S` linked after it, which moves its code by an instruction;
  `emulate.py` gives it v1.0.0 and removes its record.

## Invariants

- No write to pages 0 to 31 before every refuse check has passed. The updater never writes the
  option bytes (no `FLASH_OBKEYR` access, RM §32.4.2), system memory, or any page but 0 to 31
  and its own first page.
- Page 0 holds the stub before any of pages 1 to 31 changes, and holds it until all of them
  verify. The real page 0 is written last among the loader's pages.
- `update_resume`, `update_trap` and everything they call lie in the updater's own pages after its
  first page: never in pages 0 to 31, which change, and never in the first page, which `finish`
  erases.
- Both entries set `sp` and `mtvec` to the updater's own stack and trap, and start SysTick,
  before the first flash write or wait. On the first start `mtvec` still points at the old
  loader's trap, in a page `rewrite` rewrites, and SysTick is stopped: `boot.c:start_image` clears
  `STK_CTLR` before it jumps, and its reset value is 0 (RM §9.5.5). Every wait, those in
  `watchdog_start` included, counts on SysTick.
- The updater runs at HSI 8 MHz, as both entries find it, and changes no clock. It enables no
  interrupt and never enables enhanced read mode.
- Every flash operation ends within 16 s on SysTick, counted from the IWDG feed before it, below
  the IWDG's shortest timeout. Its opening wait, its `WRBSY` waits and its closing wait share
  that one deadline. An operation that reaches its deadline is a failed attempt, the same as a
  page that does not verify; one that completes later than typical but before its deadline goes
  on, on page 0 as on any page.
- Every erase and program starts by waiting for the controller to be idle (RM §32.5.6 and
  §32.5.7, step 3): `BSY` and `WRBSY` clear, and an earlier command that reached its deadline
  ended with `EOP` or `WRPRTERR`. So the attempt after one that reached its deadline does not
  start while the controller is still busy; a controller that is not idle by the deadline fails
  that attempt too. The closing wait is the same, since `BSY` may not show yet right after the
  launch (RM §32.5.6).
- The IWDG is fed before each flash operation. On the first start the loader has started it,
  since it starts no image without it (loader doc, Timing budget). `update_resume` starts it with
  `watchdog_start`; if the LSI does not start, the update goes on without it. A board whose option
  bytes select the hardware watchdog, which runs from every reset, is refused.
- Every stop ends in a reset: the IWDG's where it runs, a software reset (`PFIC_CFGR`
  `SYSRESET`, RM §9.5.2.10, §3.2.2) where it does not. `update_trap` is a stop.
- No software reset while the flash controller is busy: `update_main` resets through
  `flash_reset` and `update_trap` runs its steps, both waiting first, with interrupts off and up
  to a bound, until the operation in progress has ended ([loader doc, No reset while the flash
  controller is busy](ch32v203-uf2-loader.md#no-reset-while-the-flash-controller-is-busy)). The
  bound is at least 160 s at 8 MHz, ten operation bounds; a controller still busy then is reset
  anyway.
- The supply is checked before writing: the PVD at level `PLS` 100 is read before each
  operation on pages 1 to 31, before the first erase of each page-0 window, and before the erase
  of the updater's first page. Inside a page-0 window it is not read: stopping there would leave
  page 0 without a loader or a stub.
- A PVD reading is two reads of `PVDO` 1 ms apart, the first no sooner than 10 ms after the entry
  set `PVDE`; it is above the level only if both read 0. Both numbers are design choices that
  stand until the settle time is known (Timing budget).
- `BKP_DATAR8` counts the resumes that reached their first write: a resume adds one after its
  first PVD reading above the level, just before its first erase. A resume that finds seven there
  writes nothing (step L), so with the first start pages 1 to 31 are rewritten at most eight times
  without a finish. A resume that stops on a low supply before writing is not counted, so a
  supply that dips and resets the board again and again uses up no resume. `update_start` clears
  the count, `finish` and `refuse` clear it before their reset. The updater never writes `BKP_DATAR9` or `BKP_DATAR10`; the loader's image
  contract lists `BKP_DATAR8` as the updater's, so an image's own data there does not survive an
  update.
- The loader and the stub are padded with erased flash, the bytes `39 e3 39 e3`, which read as the
  word `0xe339e339` (RM §32.5.7) and read the same programmed or erased, so a loader installed by
  the ROM tool compares equal to the same build. `loader.ld` writes them with `FILL(0x39e339e3)`
  (Code map), the stub with `.fill` of the word `0xe339e339`.
- The whole updater, the embedded loader included, lies below the end of the zero-wait area,
  checked by `update.ld`.

## Design tables

### Info record

The last 32 bytes of the loader's 8 KiB (0x1FE0, in page 31) hold a record that `loader.ld`
places at that fixed address, with an assertion that the code ends before it:

| Offset | Field |
| --- | --- |
| 0 | magic `UF2L` |
| 4 | record layout, 1 |
| 8 | loader version, major, minor and patch in one word |
| 12 | board ID, `CH32V203G6-QTPy` and a NUL, as in the `Board-ID:` line of `INFO_UF2.TXT` |
| 28 | reserved, `0xe339e339` |

`INFO_UF2.TXT` prints the version from the same build constant, in place of the fixed
`v1.0.0` in `usb.c` today. The CRC32 of the loader is not in the record: a loader cannot hold
the CRC of its own bytes without a step that patches the linked binary, and the only reader
that needs it is the updater checking its own copy, so the build puts it in the updater.

### Sequence

Pages are the 256-byte fast pages (RM §32.5.6, §32.5.7). The loader is pages 0 to 31
(0x08000000 to 0x08001FFF, RM Table 32-1); "the updater's first page" is 0x08002000.

0. **Entry.** Both entries: SysTick on; PWR and BKP clocks and `DBP` on (RM §4.2), since
   `start_image` turns them off; PVD on at `PLS` 100 (RM §2.2.2), its first reading no sooner than
   10 ms later. `update_start` clears the resume count. `update_resume` first checks that page 0
   holds the stub and goes to step R if not; then it clears and disables the tamper input as the
   loader does, clears the reset flags, goes to step L if the resume count is seven, and starts
   the IWDG.
1. **Check** (`update_check`). Any row of the refuse table that matches ends in step R. If the
   installed loader equals the embedded one byte for byte, go to step 5.
2. **Stub.** Erase page 0, program the stub, verify. Up to three attempts. The stub sets `sp`,
   sets `mtvec` to `update_trap` and jumps to `update_resume`.
3. **Rewrite pages 1 to 31** from the embedded loader, each erased, programmed and verified,
   one attempt each. On the first start a page that already equals the new one is skipped. After
   `update_resume` the first PVD reading above the level adds one to the resume count, and every
   page is rewritten without that comparison: a page whose erase or program a cut interrupted can
   read back as intended, and the RM documents no margin read that would tell it from a complete
   one.
4. **Page 0.** Erase the stub, program the real page 0, verify. Up to three attempts.
5. **Finish.** Clear the resume count, erase the updater's first page, then a software reset. The
   new loader finds the image area empty and stays in loader mode (loader doc, Boot decision).
- **R. Refuse.** Clear the resume count, erase the updater's first page, then a software reset.
  The loader in page 0 comes back unchanged.
- **L. Limit.** Write nothing, leave the IWDG off, and wait.
- **Stop.** Three failed attempts on page 0, one on pages 1 to 31, a PVD reading below its level,
  or an exception: stop feeding and wait, or without the IWDG reset once the flash controller is
  idle, at the bound of that wait at the latest. An exception waits
  in `update_trap`; any other stop returns from `update_run` and waits in `update_main`'s closing
  loop. The reset then leads wherever page 0 leads. A resume that stops before its first write has not
  been counted, so a low supply without the IWDG costs one reset per pass and no resume.

### Refuse table

`update_check` takes the rows in order; the first that matches is the reason.

| Check | Register or data | Refused when | Source |
| --- | --- | --- | --- |
| flash size | `ESIG_FLACAP`, 0x1FFFF7E0 | not 32 (KiB) | 0x0020, observed on a QT Py CH32V203G6. RM §31.2.1 defines only the unit (KiB). DS Table 2-1 gives 32K for the G6, the zero-wait area (note 1); the tree's 224 KiB (`upload.h` `FLASH_SIZE`, [peripherals doc](ch32v-peripherals.md)) counts the non-zero-wait area too |
| chip | chip ID word, 0x1FFFF704 | not of the form 0x203605x0; the digit x is not compared | 0x20360510, observed on a QT Py CH32V203G6, which matches the CH32V203G6U pattern 0x203605x0 of WCH EVT `DBGMCU_GetCHIPID` (cited as in `patches/ch32v307.zon`); not in RM V2.5 or DS V2.7 |
| option bytes | `FLASH_OBR.OBERR` | 1: the protection state is not known | RM §32.4.6 |
| hardware watchdog | `FLASH_OBR.IWDG_SW`, bit 2 | 0: the IWDG runs from every reset and cannot be left off, which step L needs: there `limit` would end in an IWDG reset, again and again | RM §32.4.6 (bit 2, the IWDG hardware enable bit), §32.6 Table 32-4 (1: disabled by hardware), §7.2.1 (the option enables the IWDG permanently after reset) |
| read protection | `FLASH_OBR.RDPRT` | 1: pages 0 to 15 are write-protected whatever `FLASH_WPR` says | RM §32.4.6, §32.2.2 |
| write protection | `FLASH_WPR` bits 0, 1, 2 | any is 0. Each bit covers 4 KiB: bits 0 and 1 the loader, bit 2 the updater's first page | RM §32.4.7 |
| embedded loader | the payload | not 8 KiB, its CRC32 differs from the build's, or its record lacks the magic or the board ID | build |
| installed loader | flash 0x0000 to 0x1FFF | its record names another board; or it has no record and no `Board-ID: CH32V203G6-QTPy` line | `usb.c` `INFO_UF2` |
| equal | flash 0x0000 to 0x1FFF | not refused: equal to the payload, so finish only | |

A downgrade is not refused: installing an older release is the way back from a bad one without
BOOT0. A board whose updater page is write-protected cannot be erased by step R either; the old
loader starts the updater again after each reset, and its start count sends it to loader mode
after the fourth (loader doc, Boot decision).

### Phases

| Phase | Page 0 holds | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `check` | old loader, or the new one | `update_start`, from a loader | refused: `refuse`; equal: `finish`; else `stub` | updater |
| `stub` | old page 0, erased, then the stub | `check` | stub verifies: `rewrite`; PVD low before the first erase, or three failed attempts: `stop` | updater |
| `rewrite` | stub | `stub`, or `update_resume` below the limit | pages 1 to 31 verify: `page0`; a failed attempt or PVD low: `stop`, which costs a resume only once this resume has written | updater |
| `page0` | stub, erased, then the new page 0 | `rewrite` | verifies: `finish`; PVD low before the first erase, or three failed attempts: `stop` | updater |
| `finish`, `refuse` | new loader, or the one found | `page0`, `check`; `refuse` also `update_resume` without the stub | first page erased: software reset; PVD low: `stop` | updater |
| `limit` | stub | `update_resume` that finds seven counted resumes | the backup domain losing power, then the stub; or BOOT0 | nobody |
| `stop` | any | a failed attempt, PVD low, an exception | IWDG reset, or a software reset where the IWDG is off, once the flash controller is idle | hardware, or updater |

### Ownership

The updater is the only code running; nothing is shared with an interrupt.

| Resource | Written by | Rule |
| --- | --- | --- |
| pages 0 to 31 | updater, after `check` | in the order of the Sequence |
| updater's first page | loader (upload), updater (`finish`, `refuse`) | erased last; holds only the entry jump |
| updater's other pages | loader (upload) only | never written by the updater |
| IWDG | loader or `update_resume` starts it; updater feeds | fed before each flash operation, never in `stop` |
| SysTick | each entry starts it | free-running; every wait reads it |
| `sp`, `mtvec` | each entry, then the stub | the updater's own, before any write |
| `PWR_CTLR` (`DBP`, `PVDE`, `PLS`), reset flags, tamper control | each entry | set at entry; `update_resume` also clears the reset flags and the tamper input, as `boot.c` does |
| `BKP_DATAR8` | updater | the resume count, as in the Sequence |
| option bytes, `BKP_DATAR9`, `BKP_DATAR10` | nobody | read only (`FLASH_OBR`, `FLASH_WPR`) |

### Events × phases

| Event | `check` | `stub` | `rewrite` | `page0` | `finish`, `refuse` | `limit` |
| --- | --- | --- | --- | --- | --- | --- |
| power cut | old loader starts the updater again | BOOT0-only from the erase until a stub program completes | stub, then `update_resume` | BOOT0-only from the erase until a program completes | see Boot after a cut | stub, then `update_resume`, if the backup domain lost the count; else `limit` again |
| NRST | old loader: `tap_wait`, then the updater again with the start count one higher; a second NRST in the window or a fourth start: loader mode | as power cut | as power cut; the resume count is one higher if this resume had reached its first write | as power cut | as power cut; a loader in page 0 decides by `PINRSTF` (loader doc, Boot decision) | `limit` again: the backup domain keeps the count (RM §3.2.2) |
| IWDG expiry | old loader, in loader mode (`IWDGRSTF`) | as power cut | as power cut | as power cut | as power cut, except that a loader in page 0 stays in loader mode | impossible: the IWDG is off, and `check` refuses a board with the hardware watchdog |
| software reset (a stop without the IWDG) | impossible: the IWDG runs | impossible: the IWDG runs | as power cut | as power cut | the reset of the Sequence | impossible |
| verify mismatch, or operation deadline reached (the opening `BSY` wait included) | n/a | a failed attempt: again, at most three | `stop` | a failed attempt: again, at most three | ignored: the reset follows | n/a |
| PVD low, where it is read | n/a | before the first erase: `stop`, page 0 unchanged | `stop`; before this resume's first write it is not counted | before the first erase: `stop`, stub kept | `stop` | n/a |
| exception | `stop` | `stop` | `stop` | `stop` | `stop` | `stop` |

### Boot after a cut

What the next reset with BOOT0 low leads to, by what page 0 and the updater's first page hold.
The core starts at address 0, the alias of flash when booting from it (RM §1.3), where the
loader's `_start` lies today (`loader.ld`).

| Page 0 | Updater's first page | Result |
| --- | --- | --- |
| old loader | present | old loader starts the updater, which checks again |
| old loader | erased (after `refuse`) | old loader, in loader mode |
| erased or torn | present | BOOT0-only: `page 0 erased` or `page 0 torn` |
| stub | present | `update_resume`: rewrite, page 0, finish; after seven counted resumes, `limit` |
| new loader | present | new loader starts the updater, which finds it equal and finishes; after four starts without a host, loader mode with the updater as its image, which the next eject or power cycle starts |
| new loader | erased | loader mode |
| old or new loader | torn | a word that still decodes starts under the IWDG, which returns to the loader; a jump into `update_resume` finds no stub and goes to `refuse` |

### Entry points × state

| Entry | Reached from | Page 0 it can find | Action |
| --- | --- | --- | --- |
| `update_start` | a loader's jump to 0x00002000 | old loader, new loader | entry, then `check` |
| `update_start` | no path: only a loader jumps there, and none runs with these in page 0 | stub, erased, torn | impossible |
| `update_resume` | the stub, after any reset | stub | entry, then `rewrite` (no `check`: pages 1 to 31 may be part rewritten, and only the stub jumps here); at the limit, `limit` |
| `update_resume` | a torn updater first page whose word 0 jumps here | a loader | `refuse`: nothing in pages 0 to 31 is written |
| `update_trap` | any exception during the update | any | `stop` |

### BOOT0-only states

The ROM bootloader in system memory (0x1FFF8000, RM Table 32-1) is selected by BOOT0 high
whatever main flash holds (RM Table 1-1; the G6 has no BOOT1 pin and pulls it low inside,
DS §3.2 note 5), and the pin is latched at every reset (RM §1.3). The updater never writes
system memory or option bytes, so the ROM tool and the loader's installation steps recover every
state below.

| State | Cause |
| --- | --- |
| `page 0 erased` | a cut, NRST or exception after an erase of page 0 in `stub` or `page0` (the stub erase, the page-0 erase, either on any attempt) and before its program completes |
| `page 0 torn` | a cut or NRST during an erase or program of page 0 (stub erase, stub program, page-0 erase, page-0 program) |
| `page 0 does not verify` | three failed attempts in `stub` or `page0`: a mismatch, or an operation that reached its deadline |
| `resume limit` | seven counted resumes without a finish, then an eighth resume: a page of 1 to 31 that never verifies, a supply that drops below the PVD level after every resume's first write, a controller that never completes. It lasts until the backup domain loses power, which starts the count again |

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| page erase, 256 bytes | 16 ms typical, no maximum given | DS Table 4-17 | no early deadline: the operation bound below |
| page program, 256 bytes | 2 ms typical, no maximum given | DS Table 4-17 | as above |
| operation bound | 16 s on SysTick from the IWDG feed before the operation; at most 16.4 s with the HSI 2.2 % slow | design choice; HSI accuracy DS Table 4-13 | every flash operation: its opening wait, its 64 `WRBSY` waits and its closing wait share the deadline. With the verify and the next PVD reading, the time between feeds stays below the IWDG's shortest timeout, so the IWDG never fires inside an operation that keeps to the bound. One that outlives its deadline keeps running after the code stops waiting and feeding, and the IWDG can then expire inside it |
| reset wait | until the operation in progress has ended, or a poll count runs out that lasts at least ten operation bounds, 160 s, with polls of at least 3 cycles at 8 MHz | design choice; loader doc, No reset while the flash controller is busy | every software reset: `finish`, `refuse`, a stop or an exception without the IWDG. After an operation that ended normally it returns at its first poll; after one that reached its deadline it lasts until that operation ends |
| page-0 window | up to three attempts of one erase and one program, twice per update | Sequence | the risk this design accepts |
| IWDG timeout | 17.4 to 42 s | loader doc, Timing budget (RM §7.2.1, §7.3) | fed before each operation |
| LSI start | 10 ms threshold, ten tries, as `watchdog_start` | loader doc, Timing budget | `update_resume`: gives up within about 100 ms of SysTick and goes on without the IWDG |
| resume limit | seven counted resumes; the eighth writes nothing | design choice | bounds the rewrites of pages 1 to 31 to eight per loss of the backup domain's power, against an endurance of 10K cycles minimum, measured, not guaranteed (DS Table 4-18) |
| PVD level | `PLS` 100: 2.81 V falling, 2.89 V rising, typical at normal temperature | DS §4.3.2 Table 4-4 | against programming at 2.4 V minimum (DS Table 4-17) and the PDR at 1.9 to 2.4 V (DS Table 4-4) |
| PVD settle time after `PVDE` | not given in RM V2.5 or DS V2.7 | **open** | the wait below stands until it is known |
| PVD reading | first read no sooner than 10 ms after `PVDE`; two reads 1 ms apart, above the level only if both read 0 | design choice | every supply check. A wrong "above" skips the check silently, a wrong "below" costs a stop and a reset; the wait keeps the first read out of a settle time shorter than 10 ms, and the second read rejects a single wrong "above" |
| flash access clock | HSI 8 MHz, halved with `SCKMOD` 0; limit 60 MHz | RM §32.4.4; DS Table 4-17 Fprog | no clock change needed |
| SysTick | HCLK/8 at 8 MHz, as `boot.c` | `hardware.h` `BOOT_TICKS_PER_MS` | every wait |

### Spec rules

The rules come from the RM, not from a standard; the updater file itself is an ordinary UF2,
under the loader's spec rules.

| Clause | Rule | Test |
| --- | --- | --- |
| RM §32.2.1 note | erase code runs from the zero-wait area: the updater lies below 0x8000 on the G6 (DS Table 2-1 note 1) | `update.ld` assertion |
| RM §32.5.2, §32.5.5 | `KEYR` then `MODEKEYR`, each KEY1 then KEY2 with nothing between; a wrong sequence locks until reset | emulator lock model |
| RM §32.5.7 | fast page erase: wait for `BSY` to clear, `STRT`, wait for `BSY`, read back `0xe339e339` | emulator flash model, which fails a test on any `STRT`, `PGSTRT` or flash data write while `BSY` is set; host test of the opening wait |
| RM §32.5.6 | fast page program: wait for `BSY` to clear, each word after `WRBSY` clears, `PGSTRT`, wait for `BSY`, read back | as above |
| RM §32.5.7 note | erased flash reads `0xe339e339` as a word, byte 0x39 at even and 0xe3 at odd addresses; the padding holds those bytes | `test_loader_fill` |
| RM §32.3 notes 1, 3 | enhanced read mode is off after any reset and the updater never sets it | review |
| RM §32.4.6, §32.4.7, §32.2.2 | protection is read before any write; the emulator's flash refuses protected pages and sets `WRPRTERR` (RM §32.4.3) | `update_check` host tests, `test_update_refused` |
| RM §9.5.5 | SysTick is off after reset; each entry starts it before its first wait | `test_update_without_lsi` |
| RM §32.4.3, §32.5.6 | no software reset while `BSY` or `WRBSY` is set, or while a launched command has set neither `EOP` nor `WRPRTERR`; the wait is bounded | `test_update_without_lsi`, `test_update_stop_waits_for_the_controller`, `test_update_trap_waits_for_the_controller`, `test_reset_wait_patched_out`, `test_reset_wait_is_bounded`; `flash.c` host tests |
| RM §2.2.2, §2.4.2 | `PVDO` is valid only with `PVDE` set, and 1 means below the level | `test_update_low_supply`, `test_update_pvd_settle` |

## Prior art

- The loader's own upload rule (loader doc, Invariants): erase the image's first page before
  any other and program it last, so an interrupted upload leaves an empty image area. The updater
  applies it one level down: the stub keeps page 0 bootable while the pages behind it change, and
  the real page 0 goes last. The updater's finish reuses the loader's "first word erased means
  loader mode" rule instead of a new flag.
- `boot.c`: the flash erase and program sequences, `watchdog_start`, the tamper and reset-flag
  handling are reused unchanged in order, the flash and watchdog parts moved to `flash.c`. What
  differs is the deadline on each flash operation: the loader leaves a stuck controller to the
  watchdog, but `update_resume` can run without one when the LSI fails. The opening `BSY` wait is
  new to both. The resume count follows the loader's start count in `BKP_DATAR9`.
- `hals/flash.zig`: not used. `Region` refuses any range below the running image's end
  (`error.Overlap`), which is the point here, and the updater is C beside the loader. Its WPR
  rule (one bit per 4 KiB) is reused; its deadlines of four times the typical time are not, since
  a deadline that ends a page-0 operation early leaves page 0 without a loader.
- [uf2-samdx1 `src/selfmain.c`](https://github.com/microsoft/uf2-samdx1/blob/master/src/selfmain.c):
  an application carrying the new bootloader, a CRC check of it, rows written in order from
  offset 0 without read-back, then the application's first words cleared so the board stays in
  the bootloader. Reused: the carried image, the CRC check and the self-destruct. Differs: a cut
  anywhere in its loop leaves a broken bootloader; here only the two page-0 windows do.
- [tinyuf2 `apps/self_update`](https://github.com/adafruit/tinyuf2/tree/master/apps/self_update)
  with `ports/stm32f4/board_flash.c` `board_self_update`: an embedded image, a sanity check of
  size, stack pointer and reset vector, writes repeated until a compare of the whole image
  matches, then the first vector entries cleared. Reused: the check before writing and the compare
  after. Differs: nothing guards against a power cut, and it checks no protection, chip, board or
  supply.

## Shared patterns

- [CH32V203 UF2 loader](ch32v203-uf2-loader.md): image contract, boot decision, watchdog,
  installation and recovery.
- [WCH CH32V ADC, timers, flash, watchdogs, RTC and CAN](ch32v-peripherals.md): flash rules,
  zero-wait area, write protection bits.

## Evidence

The emulator and host tests below exist; the bench runs are planned.

`emulate.py` gains: `FLASH_WPR`, `FLASH_OBR`, `ESIG_FLACAP` and the chip ID word as settable
values; erase and program of any main-flash page that `FLASH_WPR` and `RDPRT` allow, with
`WRPRTERR` and no change otherwise, in place of today's image-area-only assertions; an
assertion on every write that it lies in pages 0 to 31 or the updater's first page; a settable
`BSY` time per operation, a settable delay after `STRT` or `PGSTRT` before `BSY` shows, a
settable `WRBSY` time per buffered word, `EOP` set when the operation ends, and a test failure
on any `STRT`, `PGSTRT`, flash register or flash data write while an operation runs; SysTick that
counts only once `STK_CTLR` enables it; `PVDO` settable per operation
or as a function of the time since `PVDE` was set, with a record of each read and its time;
`PFIC_CFGR` software reset, which fails a test while an operation runs unless the test expects
it; an exception right after a chosen operation's launch; a counter of flash operations (each `STRT` of an erase, each
`PGSTRT` of a program) that cuts power or pulls NRST after, or in the middle of, a chosen one, where cut point 0 lies in `check` before the first
operation; and execution past the image entry when the image is the updater. A power cut clears
the backup registers and sets `PORRSTF`; NRST keeps them and sets `PINRSTF`. After a cut it
starts the chip with BOOT0 low and classifies page 0: if it is neither the old loader, the stub
nor the new loader, the board is in `page 0 erased` or `page 0 torn`, since the core's behavior on
such a page is not documented, and the test checks instead that every other page holds its old
content, its new content or erased flash.

| Test | Fixture | Asserts |
| --- | --- | --- |
| `test_update_power_cut_after_every_operation` | installed: an 8 KiB loader stand-in with the `Board-ID` line and no record, different from the new loader in every page; new: the built loader; the updater in the image area, IWDG on as the loader leaves it | a clean run first: the operations are page 0 erase, stub program, 31 erase and program pairs, page 0 erase and program, the updater's first page erase. Then a cut at point 0 and after each operation, one per run, once as a power cut and once as NRST. **Exactly two cut points are BOOT0-only** in both variants: after the first operation and after the third from last (the two erases of page 0), both `page 0 erased`. Every other cut ends, after any resume, tap wait or loader mode and eject, in the new loader attached, its `INFO_UF2.TXT` version, flash 0 to 0x1FFF equal to the new loader, and an empty image area |
| `test_update_power_cut_during_every_operation` | same | a cut or NRST in the middle of each operation, in two variants: the first half of the page's words changed, or the second half. BOOT0-only exactly for the four operations on page 0 (`page 0 torn`); every other cut ends as above |
| `test_update_slow_page0` | as above; `BSY` lasts 100 ms on every page-0 erase and program | ends with the new loader, one attempt per window |
| `test_update_equal_loader` | installed: only the ELF segments of the built loader, every other byte erased; new: the same build | one operation, the erase of the updater's first page, then loader mode |
| `test_update_through_the_loader` | the built loader with a changed record version, then `ch32v203_uf2_update.uf2` copied to its drive over the MSC host model | of pages 1 to 31 only page 31, which holds the record, is rewritten; flash 0 to 0x1FFF ends equal to the new loader |
| `test_update_refused` | the built loader installed, with one refuse row's register values per run: `FLASH_WPR` bit 0, 1 or 2 clear, `RDPRT`, `OBERR`, `IWDG_SW` 0, another flash size, a chip ID outside 0x203605x0; and the stand-in without the board line | no write to pages 0 to 31; the only write is the erase of the updater's first page, and none where bit 2 is clear; the built loader comes back in loader mode, through its start count where bit 2 is clear |
| `test_update_page_never_verifies` | page 5 never verifies | `resume limit` after the eighth resume: the stub stays, no page of 1 to 5 is erased more than eight times, pages 6 to 31 hold old or new content, the IWDG is off |
| `test_update_without_lsi` | the stub in page 0, SysTick in its reset state, `LSIRDY` never set; runs: clean, `BSY` for 20 s, past the operation deadline, once on page 7, and on every pass | `watchdog_start` gives up within about 100 ms of SysTick. Clean: the new loader. Once: the operation ends at its deadline, the software reset follows once `BSY` clears, then the new loader. Every pass: `resume limit` after the eighth resume |
| `test_update_stop_waits_for_the_controller` | as above; `WRBSY` for 20 s after one word of page 7's program; in another run, page 7's erase shows no `BSY` and sets `EOP` after 20 s | each run: the operation ends at its deadline, the software reset comes only after the controller is idle, then the new loader |
| `test_update_trap_waits_for_the_controller` | as above; an exception right after page 7's `STRT`, with `BSY` for 100 ms; in another run with no `BSY` shown and `EOP` after 100 ms | `update_trap` resets only once the erase has ended, then the new loader |
| `test_reset_wait_patched_out` | the bound of the wait patched to no poll, in the loader and in the updater; the busy controller of the tests above | negative control: at `leave`, at the stop and in `update_trap` the model catches a reset while the operation runs |
| `test_reset_wait_is_bounded` | the bound patched to 2048 polls; a controller that never ends its operation, at `leave`, at the stop and in `update_trap` | each site polls `FLASH_STATR` exactly as often as the bound says and then resets anyway; the updater then ends with the new loader |
| `test_update_low_supply` | `PVDO` 1 before the stub's first erase; in another run before page 7's erase; in a third, the stub in page 0, `LSIRDY` never set, and `PVDO` 1 for the first 300 ms of the run, then 0, so that more than one pass reads it low after `watchdog_start` has given up | `PVDO` is read before each operation on pages 1 to 31, the first erase of each page-0 window and the first page's erase, and never inside a window, each time as two reads 1 ms apart, the first no sooner than 10 ms after `PVDE`. First run: no write, old loader in loader mode. Second: the stub stays, and with `PVDO` 0 after the reset the run ends in the new loader. Third: software resets with no write and no resume counted while `PVDO` is 1, then the new loader |
| `test_update_pvd_settle` | `PVDO` reads 0 for the first N µs after `PVDE` is set and 1 after, for N from 0 to just under 10 ms; once from `update_start` with the old loader, once from the stub | the update stops before its first write: from `update_start` the old loader is unchanged, from the stub no page changes and the resume count is unchanged |
| `test_loader_fill` | the built loader's binary, the same loader linked with its symbols kept, and the embedded payload | every byte that no symbol covers reads as erased flash, 0x39 at even and 0xe3 at odd addresses; the last word before 0x1FE0 and a word in the alignment gap between `.text` and `.trap` are such bytes; the payload is the loader |
| `test_update_torn_first_page` | the new loader installed; the updater's first page holds only a word that jumps to `update_resume` | `refuse`: no write to pages 0 to 31, the first page erased, loader mode |

Host tests in `tests.zig`, against `check.c` and `update.c` with the fake flash the upload
tests use:

- One test per row of the refuse table, each with every other input valid; a test that the first
  matching row is the reason; a test that `FLASH_WPR` bits other than 0, 1 and 2 are ignored.
- An installed loader without a record is accepted by its `Board-ID` line; one with a record for
  another board is refused although the line is present.
- The first pass writes the stub before any of pages 1 to 31, skips equal pages, and writes
  page 0 last.
- `update_resume` rewrites every page 1 to 31, counts each resume once it is about to write, and
  counts none that stops on a low supply before its first erase.
- A cut after every operation, followed by a resume, ends with the new loader, with the same two
  BOOT0-only cut points as the emulator test; and a cut after every operation of that resume as
  well, which the emulator is too slow to sweep.
- Page 0 verifying on the third attempt: the window holds three erase and program pairs and no
  more. A page of 1 to 31 gets one attempt, and its failure stops the run.
- An operation that reaches its deadline counts as a failed attempt; a resume that finds seven
  counted resumes writes nothing.
- The deadline holds for the whole operation, counted from the feed: with each `WRBSY` wait
  300 ms long, a program fails at 16 s from its feed, although no single wait reaches 16 s.
- Each attempt starts with the `BSY` wait: after an attempt that reached its deadline with `BSY`
  still set, the next attempt writes nothing to the controller until `BSY` clears, and fails at
  its own deadline if it never does.
- An operation whose `BSY` shows late ends before the next write to the controller.
- The reset wait returns once `BSY` and `WRBSY` are clear; after a command that reached its
  deadline, whether or not its `BSY` showed, only once it has ended; and after its bound with
  a controller that never clears, having polled exactly that often. Its bounds last at least ten
  operation bounds at 96 MHz and at 8 MHz, and the updater's fits the register `update_trap`
  counts it in.

Bench, on the QT Py CH32V203, hands-free: no BOOT0, and no run cuts inside a page-0 window.

- A read-out image, uploaded through the loader, prints the CRC32 of flash 0 to 0x1FFF over its
  CDC port.
- A clean update from the current loader: the version in `INFO_UF2.TXT`, then the read-out
  image's CRC equal to the build's; then `uf2_selftest` and its return paths.
- A fault build of the updater (a build option names the operation k and the pass) issues a
  `PFIC_CFGR` system reset right after the `STRT` or `PGSTRT` of operation k, for each erase and
  program of pages 1 to 31 and the erase of the updater's first page; its resume records in
  `BKP_DATAR1` to `BKP_DATAR7` how many words of page k read erased, as intended, or neither,
  which the read-out image prints. One more run stops feeding in `rewrite` and lets the IWDG
  expire. Each run must end with the new version in `INFO_UF2.TXT` and the read-out CRC equal to
  the build's, which shows that a reset during an operation leaves the controller and page usable
  and that the core runs the stub at alias 0 after a system reset and after an IWDG reset.

## Open questions

- The PVD's settle time after `PVDE` is set: not in RM V2.5 or DS V2.7. Until a bench reading gives it, the updater waits 10 ms and takes two reads (Timing budget, PVD reading).
- Whether a power cut clears the G6's backup domain: DS Table 3-1-3 lists no VBAT pin for it; this decides whether a power cycle ends `resume limit`.
- A power-on reset into the stub is modelled only: the hands-free bench makes system and IWDG resets, not power cuts.
- What erased or torn flash in page 0 makes the core do is undocumented; the emulator counts such states as BOOT0-only and models a torn operation as half a page.
- A refusal is silent: the old loader cannot show a reason, so the host learns only that the version in `INFO_UF2.TXT` did not change.
- A page 0 that never changes (a fixed selector that checks pages 1 to 31 and otherwise jumps to an updater) would remove both windows from later updates; today's page 0 is not one.
