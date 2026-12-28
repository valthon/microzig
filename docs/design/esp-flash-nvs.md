# ESP flash, partition table and NVS

Covers: port/espressif/esp/src/hal/flash.zig, port/espressif/esp/src/hal/flash/, port/espressif/esp/src/hal/flash_store.zig, port/espressif/esp/src/hal/partition_table.zig, port/espressif/esp/src/hal/nvs.zig, port/espressif/esp/src/hal/nvs_format.zig, port/espressif/esp/src/hal/nvs_flash.zig, port/espressif/esp/src/hal/nvs_crash_test.zig, port/espressif/esp/src/hal/nvs_init_diff.zig, port/espressif/esp/src/hal/nvs_testdata/

## Purpose

Raw access to the boot flash of the ESP32-C3, C6 and H2, the ESP-IDF partition table, and a store
that reads and writes the same bytes as ESP-IDF's NVS, so an ESP-IDF application or tool and
MicroZig firmware can share one NVS partition written in ESP-IDF's version 2 page format. A page in
another format version makes `init` return `UnsupportedVersion` if its header is intact; a page
whose header is damaged is erased, whatever its version. Settings that ESP-IDF does not have to read
can use the portable [key-value store](kv-store.md) on the same flash API instead.

It does not encrypt or decrypt, format or install a partition table, iterate over keys, or group
keys into one transaction. The ESP32-S31 and ESP32-P4 have no flash driver: `hal.flash` is a compile
error there.

The [port README](../../port/espressif/esp/README.md#nvs-store) holds the usage, the error table
against ESP-IDF and every rule for damaged partitions. This document gives the layering, the
contracts and the order of flash operations that the power-loss guarantees rest on.

## Code map

All paths are in `port/espressif/esp/src/hal/`.

| Layer | File and symbol | Adds |
| --- | --- | --- |
| ROM calls with the cache off | `flash/esp32_c3.zig`, `flash/esp32_c6.zig`, `flash/esp32_h2.zig`: `probe`, `configure`, `transaction` | one ROM read, program or erase from RAM text |
| Device | `flash.zig:Flash` | size detection, bounds and alignment checks, bounce buffer, protection of the running image |
| Region | `flash.zig:DataRegion`, from `Flash.data_region` | offsets relative to one checked interval |
| Partition table | `partition_table.zig`: `read`, `find_data`, `Table.decode` | the ESP-IDF table at `0x8000` |
| ESP-IDF NVS | `nvs_flash.zig:open`, `nvs_flash.zig:Store` | binds `nvs.zig:Storage` to a named NVS partition |
| NVS store | `nvs.zig:Storage`, `nvs.zig:Storage.Handle` | namespaces, typed values, recovery, reclaim |
| NVS encoding | `nvs_format.zig`: `Item`, `Header`, `Iterator`, `PageIndex` | page and entry layout, CRC, walks; no flash access |
| Portable store backend | `flash_store.zig:Adapter`, exported as `hal.drivers.Flash` on the C3, C6 and H2 | the flash contract of `kv_store` over a `DataRegion` |

`nvs.zig` and `nvs_format.zig` import nothing from the target, so the host tests run the shipped
code over a simulated flash.

## Invariants

Flash:

- Everything that runs while the cache is suspended, buffers included, is in RAM or ROM.
  `transaction` is `noinline` in `.ram_text`, takes scalars and a stack buffer, and uses branches
  instead of a switch that could become a jump table in flash.
- The source of a `write` may be in flash. `read` and `write` copy through a 256-byte stack buffer
  with the cache on, so ROM never sees the caller's pointer.
- Offsets and lengths are multiples of 4 bytes, and erases and `DataRegion` bounds are whole
  sectors; anything else is `Unaligned`.
- Interrupts are masked for each transaction, not for the whole call: at most 256 bytes read or
  programmed, or one sector erased. Nothing locks the flash between transactions. Calls come from
  one context at a time, never from an interrupt, with no other SPI1 user.
- `write` only clears bits. It reads the old bytes and programs their AND with the new ones, and
  never erases or retries. An error can leave part of the range programmed.
- The size comes from the JEDEC capacity code, 256 KiB to 16 MiB; there is no list of known chips.
  If the bootloader left a complete descriptor for the same chip, its smaller size wins. A missing
  manufacturer or another capacity code is `UnsupportedFlash`.
- `init` leaves SPI0, the cache's port to the flash, as the bootloader set it. Only a RAM image, which
  has no other guarantee that the pads are attached, calls the ROM's `esp_rom_spiflash_attach`. That
  call puts SPI0 back to a one-bit read at 30 MHz on the C6, several times slower for each cache line,
  and nothing sets it right afterwards. A descriptor that cannot be used, such as one from a
  bootloader header that names a larger flash, is therefore no reason to attach: `init` reads the ID
  and writes a correct descriptor.
- `Flash` refuses to modify anything below the end of the last copy of the running image, unless the
  caller sets `allow_running_image`. `data_region` checks the actual image interval instead, because
  the usual NVS partition lies below the app, and always refuses offsets below `0x9000` (ESP-IDF
  bootloader and partition table).
- For an image started by the bootloader, the interval comes from scanning flash for ESP image
  headers with the running entry point. It runs from the first match to the end of the last, gaps
  between OTA copies included. If no image matches, or a match has segments that do not parse, the
  whole flash counts as the image. A direct-boot image uses its linker symbols, and a RAM image
  protects nothing.

Partition table:

- `read` and `find_data` validate the whole table before they return anything: magic, erased tail,
  bounds, app alignment, overlap, duplicate labels, and the MD5 entry when there is one.
- `find_data` holds one entry at a time and rereads the earlier ones to check overlaps, so a lookup
  does not put the table on the task stack.
- Flags are returned, not enforced. `nvs_flash.open` rejects a partition with any flag set,
  encrypted and read-only included, and one outside 3–64 sectors.

NVS:

- A setter or erase that returned success is in flash. `commit` checks the handle's mode and does
  nothing else.
- A setter does not change a key's type: it answers `TypeMismatch` until the key is erased. ESP-IDF
  replaces the value.
- Replacing a value is power-loss safe on a partition that this store wrote: the key reads the old
  or the new value after a reset. There are two exceptions, both shared with ESP-IDF. If a reset
  interrupts a blob rewrite before the new index is written, and the last new chunk is the last item
  on the active page with an older chunk of that key on the same page, the key can be absent
  afterwards (v5.5.1 `nvs_page.cpp`, the final-chunk check in `Page::mLoadEntryTable`). And a page
  erase cut so that the state word survives over damaged entries can cost any key on that page
  (below).
- One page stays free between operations, for reclaim to use. `init` fails with `NotEnoughSpace` if
  recovery cannot restore that.
- A read never writes. ESP-IDF erases an item whose payload fails its CRC; this store answers
  `Corrupt` and keeps it. `init` writes when there is something to repair, even if every later
  handle is read-only.
- Purging is not a guarantee against a reset. Entries are marked erased first and zeroed second, and
  recovery does not zero entries already marked erased, so a reset between the two leaves the old
  bytes in flash until the page is reclaimed.
- Handles borrow the store, which owns two page buffers. It is initialized in place, is not moved
  while handles exist, and is called from one task. After a flash error it is initialized again
  before further use.

## Design tables

### Flash transaction

| Step | C3, C6 | H2 |
| --- | --- | --- |
| Before | mask interrupts, suspend the cache | mask interrupts, wait (bounded) for SPI1 to be idle, else return `Timeout` with nothing sent, suspend the cache |
| Program, erase | ROM unlock, then the ROM call | the same, each followed by `complete` |
| After the ROM call | nothing more | `complete` waits for MSPI, then for the chip's write-in-progress bit and the suspend flag to clear, up to 600 polls 1 ms apart |
| Not idle afterwards | the ROM status is returned | MSPI: reset its state machines and turn a success into `Timeout`. If that reset or the busy wait fails: reset the system, because code cannot run from a busy flash |
| End | invalidate the cache after a program or erase, resume it, restore interrupts | the same |
| ROM status | 0 success, 2 `Timeout`, other `RomFailure` | the same |

The mask covers the whole transaction, so an interrupt that arrives during a sector erase waits
until the transaction ends. In the worst case that is the flash chip's erase time plus the unlock
and the completion wait.

Software cannot serve a radio during a sector erase: its interrupts wait, and code in flash cannot
run. Only what the radio hardware does alone goes on. This is a limit of the design. The gap is the
whole masked transaction in the table above, with the H2's waits before and after the erase. A link
that does not survive one such gap does not survive an erase, however the application spaces them.
For a link that does, the application leaves time between erases, for example a few connection
intervals. `hal.flash` erases one sector per call and does not pause, because it also runs without
an RTOS.

One NVS call can erase several pages, which the application cannot space: `Storage.init` when it
repairs a partition, and a write when only the reserve page is left. `Storage.open` writes when it
creates a namespace, but only one entry, so it erases at most one page. A larger partition makes
these erases of a write rarer, not impossible.
An application that must not lose a link calls `Storage.init`, creates namespaces and writes to NVS
while the link is down.

ESP-IDF v6.1.1 keeps the interrupts enabled whose handlers are registered as safe without the cache
(`ESP_INTR_FLAG_IRAM`), and by default yields between erase commands after 20 ms of erasing
(`spi_flash/Kconfig`: `SPI_FLASH_ERASE_YIELD_DURATION_MS`). Zephyr has the same setting for its ESP
flash driver.

### Order of NVS flash operations

A page is one sector: a header with its state and sequence number, a bitmap with two bits per entry,
and 126 entries of 32 bytes. An item is a header entry, plus data entries for a string, a blob chunk
or a version 1 blob. A blob is chunks, plus one index that names them; a version 1 blob, which only
old ESP-IDF releases wrote and this store reads but never writes, is one item with no index. The
bitmap decides what exists.

| Operation | Order | Reset in between, as `init` finds it |
| --- | --- | --- |
| Publish an item | entries, then the bitmap from the header on | the item does not exist: its programmed entries are zeroed and marked erased (`discard_stray`, `discard_item`) |
| Replace an integer or string | publish the new item, erase the old one | both exist: the older one is erased, by the active page's repair if they share it, else as the older copy of the newest page's last item |
| Replace a blob | erase leftovers of the key that its index does not claim, new chunks numbered in the other half (from 0 or 128), new index, erase the old index, erase the old chunks | new index missing: the new chunks are orphans and are erased; in the exception under Invariants, the old index and its chunks go too. Both indexes there: the old one is erased as for an integer, and its chunks with it |
| Erase an item | bitmap from the last word to the header's, then zeros if the handle purges | half-marked: the whole item is erased and zeroed. Marked, zeros not written: the bytes stay |
| Reclaim a page | mark the victim `freeing`, activate the free page, copy live items, publish them in one bitmap write, erase the victim | victim still marked `freeing`: an active destination is erased, or a free page activated, and the copy starts again from the victim. Marker gone: the copy is complete, and the half-erased page is erased |

The victim is the full page with the fewest entries marked written. If every full page has all its
entries written there is nothing to gain: the write returns `NotEnoughSpace` and the reserve page
stays free, so the reserve page never counts as capacity. Reclaim skips an item that a newer page
holds with the same namespace, type, key and chunk number. ESP-IDF v5.5.1 copies it, which can put a
stale value behind the live one and bring it back later.

Recovery trusts the page state word, which the header CRC does not cover. The erase starts only
after the copy is published, so the word misleads only if a power cut during the erase leaves it
reading as a valid state while the rest of the header still passes its CRC. The victim then reads as
`freeing` over damaged entries, or as `full` or `active` again, with older values. ESP-IDF uses the
same states and has the same exposure.

### Recovery order in `init`

| Step | Function | ESP-IDF counterpart |
| --- | --- | --- |
| 1. Read page headers; erase pages that look free but are not blank, or have a damaged header. Mark full every active page that is not the newest page | `load_header`, `init` | none: ESP-IDF leaves a damaged page on its free list |
| 2. Repair each page: torn items, damaged entries, duplicates on the active page | `repair_full`, `repair_active` | `Page::mLoadEntryTable` |
| 3. Erase the older copy of the newest page's last item. Skipped when the newest page is active and another is `freeing`: it is then an unfinished copy, which step 4 rewrites. A `freeing` page is never searched | `erase_replaced` | `PageManager::load` |
| 4. Finish an interrupted reclaim, then return `NotEnoughSpace` if no page is free | `finish_reclaim` | `PageManager::load` |
| 5. Settle keys that have both a version 1 blob and an index; incomplete indexes of the key whose chunk is the last item on the active page; and orphan chunks. The function's comment gives the rule for which value wins. Any other incomplete index stays and reads `Corrupt` | `erase_stale_blobs` | `Storage::init` |

The order matters: finishing the reclaim before step 3, or judging blobs before steps 3 and 4, gives
other results than ESP-IDF on the same partition. The README lists the states where this store
differs on purpose ([Init and ESP-IDF's](../../port/espressif/esp/README.md#init-and-esp-idfs)).

### Consumer trace

| Consumer | Uses |
| --- | --- |
| Bluetooth bonds: `drivers/src/ble/smp_bond.zig:Nvs` | one blob in a namespace opened `.read_write_purge`, so replaced keys are zeroed |
| Zigbee datasets: `examples/espressif/esp/src/zigbee_node_example.zig` | `partition_table.find_data` and a `DataRegion`, under the portable `kv_store` |
| `examples/espressif/esp/src/kv_store_reset.zig` | `hal.drivers.Flash` on its own partition |

Wi-Fi and PHY calibration do not use NVS.

## Prior art

- ESP-IDF `components/nvs_flash` is the format and the reference behavior. The store reuses its page
  and entry layout, open modes, write order and recovery rules. Where ESP-IDF releases differ on
  purging and reclaim, it follows v6.0.2: a purge zeroes erased entries, and a reclaim marks the
  victim `freeing` before it activates the free page. It departs from ESP-IDF where ESP-IDF hides
  corruption (it answers "not found" and erases) or can bring back an old value.
- `totorototo/microzig`: the page and entry encoding and the partition entry layout.
- ESP-IDF `bootloader_flash`: attaching the pins, reading the ID and setting the ROM descriptor,
  needed when the image was loaded into RAM and no bootloader ran.
- [kv-store.md](kv-store.md): a separate format, because it serves ports whose flash programs in
  larger units and has no foreign reader to stay compatible with.

## Evidence

- Bounds, image protection and size detection: host tests in `flash.zig`.
- Table validation, also after the match was found, and read errors: host tests in
  `partition_table.zig`.
- Power loss: `nvs_crash_test.zig` records a workload with purging and with ordinary write handles,
  replays it cut at every word of every program and after every completed erase, and reopens each
  result.
- Compatibility: the partitions in `nvs_testdata/` come from ESP-IDF, `idf.bin` from its partition
  generator and the others from its unmodified C++ code compiled for the host.
  `nvs_testdata/crosscheck_idf.py` and `init_diff_idf.py` run ESP-IDF's own reader against this
  store. They need an ESP-IDF checkout, so `zig build test` does not run them.
- SPI0 unchanged by `init`: `selftest_flash`, `cache_port`.
- Hardware: `selftest_flash` and `selftest_nvs`, on ESP32-C3, ESP32-C6 and ESP32-H2 (the H2 runs are
  recorded in [#127](https://github.com/valthon/microzig/pull/127)).

## Open questions

- The rule for a blob's final chunk is tested only on a state that this store wrote. ESP-IDF's own
  image of that state, `nvs_testdata/idf_state_tail_chunk.bin`, is not loaded by any host test.
- The simulated half-done erase blanks the start of the sector, marker included. A torn erase that
  leaves a valid state word over a damaged page is not simulated, and no test cuts power on a board.
- The partition table is read only at `0x8000`. A bootloader built with another offset is not
  supported.
