# Key-value flash store

Covers: drivers/src/kv_store.zig, drivers/src/root.zig, port/raspberrypi/rp2xxx/src/hal/drivers.zig, port/nordic/nrf5x/src/hal/drivers.zig, port/espressif/esp/src/hal/drivers.zig, port/silabs/efr32/src/hal/flash.zig

## Purpose

A small key-value store on raw NOR flash, shared by every port: Thread settings, Zigbee
datasets, Wi-Fi credentials and calibration on RP2xxx, portable settings on ESP. After a
power cut at any point in `store` or `remove`, the store reopens and that key reads its old or its
new value; no other key changes.

It is not ESP-IDF NVS: ESP keeps `hal.nvs`, whose format ESP-IDF and its tools
read. It is not a file system, does not encrypt, and levels wear only across its own sectors.

## Code map

- `drivers/src/kv_store.zig:Store(Flash, Key, options)`: the store. `Key` is an integer, enum,
  array or extern struct with a unique representation and no pointer fields.
  `options.max_value_len` bounds values at comptime.
- `drivers/src/kv_store.zig:TestFlash`: host flash model (see Evidence).
- Backends, each a thin adapter over an existing HAL driver:

| Backend | Driver | `write_size` | `read_size` | `erase_size` |
| --- | --- | --- | --- | --- |
| `port/raspberrypi/rp2xxx/src/hal/drivers.zig:Flash` | `hal.flash` (boot ROM, whole pages) | 256 | 1 | 4096 |
| `port/nordic/nrf5x/src/hal/drivers.zig:InternalFlash` | `hal.nvmc.Region` (absolute addresses; the adapter adds the base) | 4 | 4 | 4096 |
| `port/nordic/nrf5x/src/hal/drivers.zig:QspiFlash` | borrowed `*hal.qspi.QSPI` | 4 | 4 | 4096 |
| `port/espressif/esp/src/hal/drivers.zig:Flash` | `hal.flash.DataRegion` | 4 | 4 | 4096 |
| `port/silabs/efr32/src/hal/flash.zig:KvFlash` | MSC, one word per double-word ([packing](efr32mg24-peripherals.md#packing-and-recovery)) | 4 | 4 | 4096 (one 8 KiB page) |

- `examples/raspberrypi/rp2xxx/src/kv_store_reset.zig`: Pico 2 W using `Flash`.
- `examples/nordic/nrf5x/src/kv_store_reset.zig`: XIAO nRF52840 Sense using `InternalFlash` and
  `QspiFlash` in one image.
- `examples/espressif/esp/src/kv_store_reset.zig`: ESP32-C3 and ESP32-C6 using `Flash`.

## Invariants

- **Flash contract.** A backend provides `pub const Error`; comptime `write_size`, `read_size` and
  `erase_size`, powers of two with `read_size <= write_size <= 256`. It implements `read(offset, dest)`,
  `write(offset, bytes)` and `erase(offset)` for one sector. Offsets are `u32` relative to the region the
  backend owns, and it rejects anything outside it. Offsets and lengths are multiples of the
  matching size. Read and program calls transfer at most 256 bytes. The store moves whole units
  through its own buffer, so caller buffers need no alignment. The method shape follows
  `hal.nvs.Storage`'s contract, with geometry constants and a transfer cap.
- **A backend programs what it is told.** `write` programs its bytes over whatever the target reads,
  and does not fail because of what the target reads before or after. The store does those checks,
  and a backend may
  still verify an erase.
- **Program only erased units.** The store never programs a unit that does not read erased. A
  program cut before any bit lands leaves the unit erased, and it can be programmed again later.
  This meets the nRF52840 limit of two writes per word (`nWRITE`, PS v1.11 NVMC electrical
  specification) for a single cut per unit; repeated cuts that land no bit on the same unit are
  outside the fault model. It also meets the W25Q16JV rule that Page Program targets erased
  locations (Rev D, Page Program 02h).
- **Ordered programs.** An item's header is programmed by its own `write` call before its body. A
  sector's open marker precedes its items, which precede its ready unit, which precedes the erase
  of the sector it reclaims.
- **Commit points.** A `store` or `remove` takes effect when its item's last unit is programmed. A
  compaction takes effect when the new sector reads ready. A format of an existing store takes
  effect when the reserved sector reads as a ready format marker.
- **Eligibility only falls.** A partial erase leaves a `seq` pair as written or invalid, and a
  ready unit set or erased. No cut makes an old sector newer than a newer one.
- **Fault model.** A cut erase sets any subset of the sector's bits back to 1; a cut program lands
  any subset of its intended 0 bits. The bits a cut leaves then read the same on every boot. A
  cell left between states that reads differently from boot to boot is outside the model, as it
  is for ESP-IDF NVS, Zephyr NVS and `sequential-storage`; no store at this cost survives it
  without spare decision units per cut point. Brown-out detection that stops writes before the
  supply falls out of range is the hardware's part.
- **Never parse the reserved sector.** Of `next(active)` init reads only the open marker and ready
  unit (step 1), then checks it for `0xFF` and erases it if needed, before returning; compaction
  checks it again before opening it.
- **Verify.** Before programming a unit the store checks that it reads `0xFF`. After programming
  it reads the unit back and compares it with the intended bytes; after an erase it reads the
  sector back and checks for `0xFF`. A mismatch is a verify error.
- **Errors.** A backend or verify error is returned and marks the store `stale`. A call that needs
  the open store then reopens it from flash. `EmptyValue` and `ValueTooLong` are checked before any
  flash access. `BufferTooSmall`, `LengthMismatch` and `NoSpace` leave flash as it was after any
  stale-handle recovery. After an error from `store` or `remove`, the key reads old or new once
  reopened.
- **Single owner.** One context owns a store; no call is reentrant or ISR safe. Backends own their
  critical sections and execute-in-place rules. The RP2xxx adapter masks local interrupts around
  each ROM program and erase, and its `init` refuses a region whose XIP mapping is not identity, as
  after an RP2350 partition boot (RP2350 Datasheet §5.1.19). Its caller keeps core 1 and DMA off XIP
  during those operations (RP2040 Datasheet §§2.6.3.3 and 2.8.3.1.3, RP2350 Datasheet §§2.2.2 and
  12.14.5).

## Design tables

### On-flash layout

`sector_count >= 2` consecutive sectors of `erase_size`, used as a ring. Each field starts on a
`write_size` boundary.

| Field | Content | Read as |
| --- | --- | --- |
| Open marker, offset 0 | `id: u32` (CRC-32 of the format version, `write_size`, `erase_size`, `sector_count`, key size and `max_value_len`), `id_inv: u32`, `seq: u32`, `seq_inv: u32` | valid if both pairs are complements and `id` is ours. All `0xFF` means never opened. A ready marker with `seq = 0` records a committed format. |
| Ready unit, next unit | one unit | ready if it has a programmed bit |
| Items, from the next unit | header: `len: u16` (key and value bytes), `len_inv: u16`, `crc: u32` over `len`, key and value, `zero_count: u32` over the stored CRC, key and value, `zero_count_inv: u32`, then header padding. The body holds the key, value, a zero byte and padding. | see below |

Integers in the layout and format id input are little-endian. Key and value bytes retain their
native representation. Padding is `0xFF` and outside the CRC. The open marker and item header
each take `ceil(size / write_size)` units. A marker whose `id` pair is valid but differs from this build's
`id` is foreign, whatever its `seq` pair reads. Otherwise a marker with an invalid `id` or `seq`
pair is invalid. A cut while programming or erasing a marker can only leave a complemented bit
pair intact or leave both bits erased. It cannot change a valid ID into a different valid ID.

Items are parsed from the first. A header whose padded units all read `0xFF` ends the items. A header with
`len_inv == ~len`, an in-range length and the item inside the sector gives a stride. The item is
kept if its CRC, complemented zero count and final zero byte all verify, and skipped by its stride
otherwise. Any other header ends the items. A tombstone is an item with an empty value.
`store` rejects an empty value.

The same complement rule applies to the length and zero count. If the count pair verifies during a torn program,
any missing zero bit in the CRC, key or value makes the actual count too small, even when the CRC
collides. The final zero byte makes the last unit necessary even when the caller's last bytes
are erased bytes.

### Phases

Per sector, as init classifies it. `H` is the ready sector with the highest valid `seq`.

| Phase | Markers | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `unused` | no valid open marker; content not trusted | never opened, or erased | becomes `reserved` when it is `next(active)` | store |
| `opening` | valid open, not ready | compaction programs open | ready (becomes `active`); a cut (init treats it as `reserved` or `unused`) | store |
| `active` | `H`, with `full` set in RAM if its items end in a torn or invalid item or anything past the end of items does not read `0xFF` | ready | the next compaction's ready (becomes `data`) | store |
| `data` | ready, `seq` contiguous below `H`, at most `sector_count - 2` steps back | a newer sector reads ready | `next(active)` after the next compaction (becomes `reserved`) | store |
| `formatting` | valid ready marker with `seq = 0` | format commits in the reserved sector | every other sector erased, then the format marker erased | store |
| `reserved` | `next(active)`; content not trusted | ring position | erased, then opened by compaction | store |

Init, in order:
1. Read every open marker and ready unit. A foreign marker returns `FormatMismatch`. Two ready
   sectors with one `seq` return `Corrupt`. A ready format marker resumes format before any items
   are read. If no valid marker of ours reads ready, erase sector 0 unless it reads `0xFF`, open
   it with `seq = 1`, program ready, and continue.
2. `H` is active. Walk physically preceding data sectors with contiguous decreasing sequence numbers.
3. Parse active. Set `full` if its items end in a torn header or an invalid item, or if any
   unit from the end of items to the sector end does not read `0xFF`, so the next append compacts
   first and never programs over a dirty unit.
4. Check `next(active)` for `0xFF` and erase it if needed. Sum live item strides. A sum above
   the capacity bound returns `Corrupt`.

`format` classifies the ring as steps 1 and 2 do, without writing. If it finds an active sector,
it erases the reserved sector if needed and opens it as a ready format marker. After the marker
reads ready, both `format` and reopen skip the items and erase every other dirty sector before
erasing the marker and opening sector 0 as an empty store. A cut before the
format marker reads ready preserves the last values. A cut after it reads ready leaves the store
logically empty. This prevents partial erasure from reviving superseded records and exceeding the
live-byte bound. If classification finds empty, foreign or corrupt flash, `format` erases every
dirty sector in index order, then opens sector 0. Reopening after an interrupted index-order
format can still report a classification error. Erasing a foreign sector or one member of a
duplicate-sequence ring can also leave a valid store with stale contents. Run `format` again after an interruption to
ensure the region is empty.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `state` (`closed`, `failed`, `stale`, `open`) | `init`, `format`, any call on error | every call | single owner |
| `ring` (active, seq, data count), `append_offset`, `full`, `live_bytes` | `init`, `format`, `store`, `remove`, `remove_where`, `purge` | every call | single owner |
| `scratch` (256-byte unit buffer) | every flash access | the same call | single owner; never held across calls |
| `flash` | `init`, `format` (each takes the backend) | every call | single owner; the backend guards the hardware |

### Events × phases

The only asynchronous event is a power cut: during an erase it sets any subset of the sector's
bits back to 1; during a program it lands any subset of the intended 0 bits. Cells give what
reopening does with the sector that was in that phase.

| Cut during | `active` | `opening` (new) | `data` being reclaimed | `reserved` or `unused` |
| --- | --- | --- | --- | --- |
| item header | all `0xFF`: append there; length pair valid, integrity fails: skip, `full`; else end, `full` | n/a | n/a | n/a |
| item body | integrity fails: skip, `full`; key reads old | n/a | n/a | n/a |
| last unit programmed | key reads new | n/a | n/a | n/a |
| reserved check or erase | unchanged | n/a | n/a | still `next(active)`: checked, erased again |
| open marker | unchanged | `reserved` | unchanged | n/a |
| copy of live items | unchanged | not ready: `reserved` | unchanged | n/a |
| ready unit | reads ready: becomes `data`; else stays `active` | reads ready: `active`; else `reserved`, erased by step 4 | reads ready: `reserved`; else unchanged | n/a |
| reclaim erase | `data` | `active` | `reserved`, erased again | n/a |
| first open (empty region) | n/a | no ready marker: step 1 again | n/a | n/a |
| `format` | last values until the format marker reads ready, then the store reopens empty | n/a | never parsed once format commits | ready format marker retained until all other sectors are erased |

With `sector_count = 2`, `next(active)` is the old active sector: once the new sector reads ready,
the old one is never parsed. A second compaction in one `store` starts from the same table; a cut
in it leaves the first committed.

### Entry points × store states

| Call | `closed` (never opened) | `failed` (init returned `Corrupt` or `FormatMismatch`) | `stale` (after a flash error) | `open` |
| --- | --- | --- | --- | --- |
| `init` | run | run | run | run |
| `format` | run; ends `open` | run; ends `open` | run; ends `open` | run; ends `open` |
| `fetch`, `fetch_as` | `NotOpen` | `NotOpen` | reopen (which may erase the reserved sector), then run | run; no flash writes |
| `visit` | `NotOpen` | `NotOpen` | reopen, then run | call the visitor once per live value |
| `store`, `store_as` with valid value length | `NotOpen` | `NotOpen` | reopen, then run | capacity check (`NoSpace` with no flash writes); compact if `full` or out of room; append |
| `remove` | `NotOpen` | `NotOpen` | reopen, then run | key present: as `store`, never `NoSpace`; absent or removed: no write |
| `remove_where` | `NotOpen` | `NotOpen` | reopen, then run | append a tombstone for each live key that matches |
| `purge` | `NotOpen` | `NotOpen` | reopen, then run | compact `sector_count - 1` times |

`fetch` returns `null` for an absent key and `BufferTooSmall` for a short buffer; `fetch_as`
returns `LengthMismatch` unless the stored length is `@sizeOf(T)`. A zero-size value or a value
over `max_value_len` is a compile error for `store_as`. `store` returns `EmptyValue` or
`ValueTooLong` for those lengths. For typed reads, callers
choose a type for which the stored bytes are a valid native representation.

`visit` yields the newest valid value for each key in unspecified order. A valid newer
tombstone hides older values. A torn item does not hide an older valid item. The value slice
borrows the caller's buffer until the visitor returns. A short buffer or visitor error stops
the walk. The visitor and the `remove_where` predicate run in the store's owning context and
must not reenter the store. The predicate returns the same answer for a given key throughout
the call.

`remove_where` returns the number of keys removed. Each tombstone commits independently
using the same append path as `remove`. After an error or cut, any committed removals remain
in effect and the caller can retry the predicate after reopening.

### Compaction and capacity

Compaction opens `next(active)` as the new sector with `seq + 1`. Its source is `next(new)`: if
that is the active sector (always so at `sector_count = 2`) or a data sector, its live items
are copied, its tombstones are dropped (no older copy outlives its reclaim), and it is erased
after ready. If it is `unused`, compaction skips the source. **Live** means no valid item for
that key exists in a newer position.

`live_bytes` sums the strides of each key's newest item, tombstones included until reclaimed.
With `payload` the sector less the padded open marker and the ready unit, and `max_stride` the
largest item's stride,
the store keeps `live_bytes <= (sector_count - 1) * (payload - max_stride)`; a configuration
whose bound is below one `max_stride` is a compile error. `store` refuses an item that would break
it. `remove` keeps it, because a tombstone is no larger than the item it replaces. A compaction
moves one sector's live bytes without merging, so under the bound one of the `sector_count - 1`
non-reserved sectors holds at most `payload - max_stride`, and reclaiming it leaves room for any
item. A `store` therefore stops within `sector_count - 1` compactions. Attempting another
compaction returns `Corrupt`. Compaction at the maximum sequence returns `Corrupt` before
writing, since wrapping would break eligibility ordering.

`purge` compacts `sector_count - 1` times, so every sector holding a superseded value or a
removed key's old value is erased.

### Timing and endurance

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| nRF52840 word write | 41 µs max | PS v1.11, NVMC electrical specification | `InternalFlash.write` |
| nRF52840 page erase | 85 ms max; `nvmc.erase_page` masks interrupts throughout | PS v1.11, NVMC electrical specification | compaction |
| nRF52840 endurance | 10,000 erase cycles per page | PS v1.11, NVMC electrical specification | ring size |
| W25Q16JV page program | 0.4 ms typ, 3 ms max | W25Q16JV Rev D §9.6 | rp2xxx `Flash.write` |
| W25Q16JV 4 KiB sector erase | 45 ms typ, 400 ms max | W25Q16JV Rev D §9.6 | rp2xxx compaction |
| W25Q16JV endurance | 100,000 program-erase cycles per sector | W25Q16JV Rev D §2 | ring size |

The worst-case `fetch` scans headers and keys linearly in the item count, starting at the most
recent sector. It validates matching items and reads the selected value. When the header and
aligned key fit in one transfer, the scan reads them together. For live-byte accounting, init
keeps a bounded stack table of the newest valid records for each key in one sector at a time.
Newer sectors are scanned once per source sector to discard superseded records. When the table
fits, accounting reads scale with the item count times the number of eligible sectors.
Compaction uses the same table for its source, with reads linear in the item count. If the
table overflows, each item in that source must be checked against newer items, so init and
compaction can still take quadratic reads in the item count. Init also reads all sector markers.
`visit` uses this same traversal plus one value read per live item. `remove_where` uses the
record lengths from the traversal to account for tombstones without another key lookup. If
an append compacts the log, the walk restarts because compaction may move records it has yet
to visit.
A `store` is one append, plus at most
`sector_count - 1` compactions, each with an erase and up to a sector's worth of copies. A
compaction can also erase a reserved sector a cut left dirty. In a ring
holding only static data, each sector is erased once per trip round it. At `write_size = 256` a
4 KiB sector holds 14 item pages and the smallest item takes 2, so rp2xxx stores few keys per
sector. Other boards' parts (Pico 2 W, ESP modules, the XIAO nRF52840's P25Q16H) need their own
rows before their backends claim numbers.

### Consumer trace

| Consumer | Status | Mapping |
| --- | --- | --- |
| BLE bonds for the nRF52840 host | no store in the tree yet | Would match `drivers/src/ble/smp_bond.zig:Nvs`: one key holds the 384-byte bond table; `load` is `fetch` (`null` is an empty table); `save` and `remove` store the edited table, then `purge` in place of NVS purge mode. The store reopens itself after a flash error, so `StorageFailed` is transient. |
| RP2xxx settings | example `pico2_w_kv_store_reset` | `fetch_as` and `store_as` of fixed-size records |
| ESP portable settings | examples `esp32_c3_kv_store_reset` and `esp32_c6_kv_store_reset` | as RP2xxx, on a dedicated data partition |
| Thread settings | `modules/openthread/src/settings.zig` | one store per node, sized by `store_options` |
| Zigbee datasets | `modules/zigbee/src/datasets.zig` | rebuild the dense slot index with `visit` and match the dataset key with `remove_where` |

`store` keeps no reference to caller buffers. Offsets are region-relative and `0xFF` is the erased
value on every supported part.

## Prior art

- Upstream draft [ZigEmbeddedGroup/microzig#1067](https://github.com/ZigEmbeddedGroup/microzig/pull/1067).
  Reused: the sector ring, a reserved sector, copy-forward of live items, the `len`/`len_inv`
  check and a CRC over key and value. Changed: a host test that cuts power at every write unit
  after every prefix of a store sequence reads stale values from the draft, because a partly
  erased sector can show an erased tag over old items. This design orders sectors by `seq` and
  commits compactions in the new sector, so an erase can only remove eligibility. The draft also
  has no `remove`, does not check the stored length in `fetch`, discards errors while freeing old
  items, and needs memory-mapped reads, which the nRF52840 QSPI and ESP drivers do not offer.
- `port/espressif/esp/src/hal/nvs.zig:Storage`: the flash method shape, page sequence numbers, and
  crash tests with a write budget (`nvs_crash_test.zig`), which this extends to partial erases and
  torn bits. Its 32-byte-entry IDF format is not reused.
- Zephyr NVS: delete as a zero-length entry and a reserved sector for garbage collection. Zephyr
  ZMS: sequence counters in sector headers. Both depend on Zephyr's flash API.
- Rust `sequential-storage`: the model for the upstream draft.
- `drivers/src/base/BlockMemory.zig`: not usable, because its `write` erases first and it has no
  separate program operation.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): backends follow its adapter pattern, but the flash
  contract is a comptime type, not a vtable, because the geometry fixes the layout at compile time.

## Evidence

- Host tests in `drivers/src/kv_store.zig` run at write sizes 1, 4 and 256 and `sector_count` 2,
  3 and 5. `TestFlash` fails any program of a unit that does not read erased. It can cut power at
  a chosen operation: a cut program lands a seeded subset of its 0 bits; a cut erase sets a seeded
  subset of bits back to 1. Both operations can also land none or all of their effect. Other
  erase patterns clear the items or the markers, clear only the ready unit, or erase a seeded
  subset of item bits while keeping both markers. Torn bits then stay as left. Backend errors
  can arrive before an operation or after some or all of a program or erase lands.
  - `power cut at every operation`: every cut point of a store and remove sequence that wraps the
    ring. For every regularly sampled first-cut case, sweep all mutation cuts in reopen and
    in a purge from the reopened image. Both sweeps check old-or-new for every key.
  - `backend errors`: an error at every operation, then the next call.
  - `late backend errors`: errors at every mutation of initial open, a wrapped store and remove
    sequence, and format. Checks recovery on the same handle.
  - `purge`: early backend errors, first cuts and the same sampled second-cut sweep during a
    `purge` of a wrapped ring and of one not yet full.
  - `cut during first init and format`, `ring not yet full`, `geometry change`, `torn foreign
    marker` (including IDs whose bits nest in either direction), `dirty fresh region`: the init
    paths, including a cut `format` that leaves dirty
    sectors behind a committed format marker, a dirty append tail, and `init` and `format` on a
    seeded region that is neither erased nor formatted.
  - `capacity`: fills to the bound, removes at the bound, and checks that `NoSpace` writes nothing.
  - `sequence maximum rejects compaction before writing`, `init rejects excessive live bytes`
    and `store cuts during two compactions`: exercise the sequence and capacity guards and cut
    every mutation of a store that needs successive compactions.
  - `init and compacting store read counts` bounds backend reads on wrapped rings.
    `live key table overflow` checks accounting and compaction when the scan falls back.
  - `visit reports only live values after a torn update` covers superseded records and tombstones.
    `remove_where resumes after cuts and compaction` cuts each mutation and retries on reopen.
  - `invalid store arguments leave stale flash untouched` checks length validation before
    recovery. `keys reject nested pointer fields` checks the key representation constraint.
  - `torn item with a matching CRC` and `verify program and erase`: reject a CRC collision from a
    torn program, a dirty target unit, and short programs or erases reported as successful.
  - `repro: power cut at every flash unit after every prefix`: replays the upstream draft's
    wrapped workload and checks old-or-new for the affected key and the last values of other keys.
- Port unit tests cover adapter geometry, programs over words that do not read erased, invalid erase
  offsets, initialization failures and flash error propagation.
- The [shared workload](../../examples/shared/kv_store_reset_workload.zig)
  tests verdict replay, image changes, journal erase for reruns, journal
  erase and start-write failures, and the required results of boundary cuts in the RP2xxx examples' host test step.
- The Pico 2 W, XIAO nRF52840 Sense and ESP32-C3/C6 images use reserved scratch
  with a separate verdict journal. They check every test key on reboot after
  an interrupted store, remove or compaction. The program cuts include the
  compaction ready unit. The journal starts with the running image's CRC-32.
  Pico and XIAO hash the linker-bounded flash range including the initialized
  data load image. ESP hashes the active app's flash-format image, including
  RAM-loaded segments, from its MMU mapping through the image trailer.
  A stale or unversioned journal is erased on any boot unless it contains
  a valid failure for the running image. A blank journal
  starts a run on any boot, including after a scratch erase. An unfinished
  same-image journal with a pending cut requires a cut watchdog reset to resume.
- At startup the self-test reports the boot class, raw reset cause, journal
  state and CRC match. Every repeated verdict includes that startup line.
  Empty and unreadable journals report the match as `n/a`. A fresh run logs
  its random seed. On error the workload attempts to persist the failure code
  and counts, with a checksum bound to the running image so it can replay even
  when the start record is torn. Pin and power-on resets
  restart a finished same-image journal. Other boots report its verdict as
  `REPLAY PASS` or `REPLAY FAIL`. The USB CDC `rerun` command erases the
  journal before rebooting. On the XIAO, power-on and brownout clear RESETREAS,
  and a soft reset retains the fallback watchdog. The firmware waits for that
  watchdog to expire before it arms a cut. The wait uses the running CRV
  timeout plus one second (nRF52840 PS v1.11 §§5.3.6.8 and 6.36).
- Pico 2 W and ESP32-C3/C6 cut after the selected page or word program returns,
  or before issuing the selected sector erase. Their executable NOR is
  readable on reset. See RP2350 Datasheet §§2.2.2 and 12.14.5, ESP32-C3 TRM
  v1.4 §27.1, and ESP32-C6 TRM v1.2 §28.1. On every board an append must have
  its new value at the final program cut.
- ESP cut watchdog. The cut is the RTC watchdog (RWDT) stage 0 with a hold of
  0.5 to 16 ms, so the stage-0 action decides whether the next boot is safe:

  | Stage-0 action | RWDT after the reset | Next boot | Reset cause |
  | --- | --- | --- | --- |
  | core reset | still armed: the RTC domain is not reset, and the stages loop back to stage 0 | on the ESP32-C3 bench, a reset loop in ROM before the app could disable it | 0x09 |
  | system reset | reset with the RTC peripherals; flash boot protection takes over | normal | 0x10 |

  C3 TRM v1.4 §§12.2.2.2 and 12.2.2.4 and Table 6.1-1, C6 TRM v1.2 Table 15.2-1,
  §15.2.2.4 and Table 8.1-1. The images use a system reset, and a comptime check
  rejects any other reset action in the cut stages. Prior art: flash boot
  protection itself; ESP-IDF v6.1.1 `esp_panic_handler_enable_rtc_wdt`
  (`components/esp_system/panic.c`), which uses the same stage-0 action; and
  `hal.wdt.C6_SleepGuard`. `selftest_rwdt` keeps a core reset because its 2 s
  hold outlasts the boot to `disable_at_boot`. Any RWDT system reset, such as
  one from a host tool, therefore resumes a journal with a pending cut.
- The XIAO starts the watchdog before the selected operation. Its minimum
  watchdog timeout exceeds the internal flash word-program limit, so these
  program cuts occur between words. A reset can overlap an internal page
  erase. See the nRF52840 Product Specification v1.11 for [WDT CRV and reset
  behavior (§6.36)](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/wdt.html)
  and [NVMC `t_WRITE` and `t_ERASEPAGE` (§4.3)](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/nvmc.html).
  The QSPI sweep can interrupt the MCU's wait for external page program or
  sector erase (nRF52840 PS v1.11 §§6.19.2, 6.19.4). An external NOR operation already
  issued keeps running across the MCU watchdog reset. See the P25Q16H
  Datasheet [§5.4 and §§10.20, 10.26](https://files.seeedstudio.com/wiki/github_weiruanexample/Flash_P25Q16H-UXH-IR_Datasheet.pdf).
  The host flash model covers torn bits on power loss.

## Open questions

- rp2xxx programs through the boot ROM, which writes whole 256-byte pages. A direct Page Program
  (02h) path would allow partial pages and smaller items.
- nRF52840 BLE: pairing completes inside a connection, and an 85 ms erase with interrupts masked
  is longer than a connection event. The host must defer the bond save or use partial erase
  (`ERASEPAGEPARTIAL`). NVMC writes also disable the power-fail comparator (anomaly 242).
