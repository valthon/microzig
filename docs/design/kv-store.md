# Key-value flash store

Covers: drivers/src/kv_store.zig, drivers/src/kv_store_v1.zig, drivers/src/kv_store_test.zig, drivers/src/root.zig, port/raspberrypi/rp2xxx/src/hal/drivers.zig, port/nordic/nrf5x/src/hal/drivers.zig, port/espressif/esp/src/hal/drivers.zig, port/silabs/efr32/src/hal/flash.zig, port/microchip/samd21/src/hal/drivers.zig

## Purpose

A small key-value store on raw NOR flash, shared by every port: Thread settings, Zigbee
datasets, Wi-Fi credentials and calibration on RP2xxx, portable settings on ESP. After a
power cut at any point in `store` or `remove`, the store reopens and that key reads its old or its
new value; no other key changes. Whatever the cut left half done, that first answer stays the
answer at every later read and after every later reset.

It is not ESP-IDF NVS: ESP keeps `hal.nvs`, whose format ESP-IDF and its tools
read. It is not a file system, does not encrypt, and levels wear only across its own sectors.

**Status:** the code writes format version 2 and converts a store of version 1 when it opens it. Host tests
cover both. With version 2 and the conversion, the [reset self-test](#evidence) has passed on a board of
each of these: ESP32-C6, ESP32-H2, nRF52840 (internal and QSPI flash) and EFR32MG24. The images
for the ESP32-C3 and the RP2350 have not run with version 2, and the RP2040 has no such image.
On the SAMD21, which has no store of version 1, a self-test of its own has passed on a Circuit Playground
Express. All these tests reset the chip; none takes its power away during a change.

Version 1 assumed that the bits a cut leaves read the same on every boot, and that a cut erase only turns
zeros into ones. Where that is wrong, it can return different values at different reads, lose a key, or
fail to open.

## Code map

- `drivers/src/kv_store.zig:Store(Flash, Key, options)`: the store. `Key` is an integer, enum,
  array or extern struct with a unique representation and no pointer fields.
  `options.max_value_len` bounds values at comptime.
- `drivers/src/kv_store.zig:capacity` and `value_size`: the [bound](#compaction-and-capacity) on the live
  values, for checks at comptime.
- `drivers/src/kv_store.zig:TestFlash`, and `ConvertingTestFlash` with another `v1_write_size`: the host
  flash model (see [Evidence](#evidence)).
- `drivers/src/kv_store_v1.zig`, exported as `kv_store.version_1`: the writer of version 1 as it was. Only
  tests of the conversion use it.
- `drivers/src/kv_store_test.zig`: the tests on undecided bits.
- Backends, each a thin adapter over an existing HAL driver:

| Backend | Driver | `write_size` | `read_size` | `erase_size` |
| --- | --- | --- | --- | --- |
| `port/raspberrypi/rp2xxx/src/hal/drivers.zig:Flash` | `hal.flash` (boot ROM, whole pages) | 256 | 1 | 4096 |
| `port/nordic/nrf5x/src/hal/drivers.zig:InternalFlash` | `hal.nvmc.Region` (absolute addresses; the adapter adds the base) | 4 | 4 | 4096 |
| `port/nordic/nrf5x/src/hal/drivers.zig:QspiFlash` | borrowed `*hal.qspi.QSPI` | 4 | 4 | 4096 |
| `port/espressif/esp/src/hal/drivers.zig:Flash` | `hal.flash.DataRegion` | 4 | 4 | 4096 |
| `port/silabs/efr32/src/hal/flash.zig:KvFlash` | MSC, one word per double-word ([packing](efr32mg24-peripherals.md#packing-and-recovery)) | 4 | 4 | 4096 (one 8 KiB page) |
| `port/microchip/samd21/src/hal/drivers.zig:InternalFlash` | `hal.flash.Region` (whole pages, eight rows a sector: [geometry](#geometry-of-the-samd21)) | 64 | 4 | 2048 |

  `examples/espressif/esp/src/zigbee_node_example.zig` and `zigbee_api_selftest_board.zig` each
  define their own adapter over `hal.flash.DataRegion`, with the ESP geometry above.
- `kv_store_reset.zig` in `examples/raspberrypi/rp2xxx/src/` (Pico 2 W),
  `examples/nordic/nrf5x/src/` (XIAO nRF52840 Sense, both flashes) and
  `examples/espressif/esp/src/` (ESP32-C3, ESP32-C6, ESP32-H2), and `examples/silabs/efr32/src/kv_selftest.zig`
  (XIAO MG24): board self-tests over `examples/shared/kv_store_reset_workload.zig`. After the cuts it
  measures the cost of open and store with `kv_store_costs.zig` and `stack_probe.zig` beside it.
- `examples/microchip/samd21/src/kv_store_self_test.zig` (Circuit Playground Express): a board self-test of its own.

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
  and leaves them out where it programs over a unit that a cut may have left undecided. A backend may
  still verify an erase.
- **Fault model.** A power cut during a program or an erase leaves every bit that the operation was
  changing in any of three states: old, new, or *undecided*. An undecided bit can read 0 or 1 at each
  read, within one boot and across boots, and can read steadily for any time before it changes. It
  stays so until an erase of its sector completes. A unit can therefore read erased, or read exactly
  as intended, and still be undecided, and no number of reads shows that it is settled.
- **A cut erase.** It can leave any mix, in the erase block at which it was cut. The SAMD21 programs a
  row before it clears it: ones turn into zeros first, single bits at the start and then all of them,
  undecided bits included. After that the bits turn to one in random order. So an early cut can leave a
  header intact, complete an undecided pattern of zeros and damage a few other bits. The design holds
  for that order and for an erase that never programs. Which of the two the other parts do is not
  known: the W25Q16JV data sheet says only that data corruption may happen if a reset meets an erase
  or a program (Rev H, Enable Reset and Reset Device).
- **What the store relies on.** A program that completes on erased units reads as written, and an
  erase that completes reads erased, from then on. The store does not rely on a second program over
  an undecided unit: that unit counts as undecided afterwards. On the SAMD21 such a program settles
  only the bits that it turns to zero. What else could matter is under
  [What rests on unmeasured behavior](#what-rests-on-unmeasured-behavior).
- **Two cuts in a row.** The rules hold for up to two cuts without a finished change between them.
  Wherever a cut can leave a unit undecided and later code has to rely on something at that place,
  there are three units or two of the kind, so that one of them is a first and complete program.
  [Three cuts in a row](#limits) need one more of each.
- **The last operation is in doubt.** Of all that a session changed, a cut can leave only the last
  program or erase undecided. Something programmed later proves that it completed. Open decides by
  that order, never by reading a unit again.
- **One read decides.** Two reads of something undecided can give two answers, so an open takes one. It
  reads the markers and slots once, and all its steps use what that read gave. A compaction decides
  everything about one key in one pass over the sector, which reads each item once, and checks the
  copy. The CRC of an item is taken over the same read of the key that then names it.
- **Patterns, not bits.** What makes a sector or an item valid is an exact pattern with ones and
  zeros. An erase that programs first makes all of it zero, which is no pattern. An `id` or `seq` of
  all zeros or all ones is never valid, because a cut erase can leave one unit reading zero beside one
  reading erased.
- **Erase before use.** A sector is erased right before it is opened, whatever it reads, unless this
  session has already erased it.
- **The log is not touched.** Discard, a compaction, `purge` and `format` erase or void only sectors
  that are not in the log at that moment. The one exception is a `format` that finds
  [no usable store](#entry-points--store-states): it gives up the log first.
- **Commit points.** A `store` or `remove` takes effect when its commit unit reads exact. A
  compaction, a format and an upgrade step take effect when the new sector reads ready. A cut in
  that unit gives either result, and the next open makes that result permanent before it returns.
- **Verify.** Before programming a unit the store checks that it reads `0xFF`, and afterwards
  compares it with the intended bytes; after an erase it checks the whole sector for `0xFF`. A
  mismatch is a verify error. Session guards and the repair programs of open skip both checks.
  `fetch` and `visit` check the CRC over the bytes they return, and give a verify error, never wrong
  bytes.
- **Errors.** A backend or verify error is returned and marks the store `stale`. The next call that
  needs the open store reopens it from flash on the same handle, and treats the failed operation as
  a cut although there was none: the key reads old or new, and the reopening can repair as after a
  cut. `EmptyValue` and `ValueTooLong` are checked before any flash access. `BufferTooSmall`,
  `LengthMismatch` and the `NoSpace` of `store` leave flash as it was after any such reopening. The
  `NoSpace` of an [upgrade](#upgrade-from-version-1) drops no value.
- **Single owner.** One context owns a store; no call is reentrant or ISR safe. Backends own their
  critical sections and execute-in-place rules. The RP2xxx adapter masks local interrupts around
  each ROM program and erase, and its `init` refuses a region whose XIP mapping is not identity, as
  after an RP2350 partition boot (RP2350 Datasheet §5.1.19). Its caller keeps core 1 and DMA off XIP
  during those operations (RP2040 Datasheet §§2.6.3.3 and 2.8.3.1.3, RP2350 Datasheet §§2.2.2 and
  12.14.5).

## Design tables

### On-flash layout

`sector_count >= 2` consecutive sectors of `erase_size`. A **unit** is `max(write_size, 4)` bytes, and
every field starts on a unit. Integers are little-endian. Key and value bytes keep their native
representation. Padding is `0xFF`, except in the two patterns, where it is zero.

| Field | Content | Read as |
| --- | --- | --- |
| Marker, offset 0, padded | `id: u32` (CRC-32 of the format version, `write_size`, `erase_size`, `sector_count`, key size and `max_value_len`), `~id`, `seq: u32`, `~seq` | valid if both pairs are complements, `id` is ours and neither is all zeros or all ones |
| Ready slots 1, 2 and 3, each padded | `(mask, ~mask)`: one bit per sector, in whole 16-bit words. The mask names the sectors that make up the log, this one included. | exact if a complement pair that names this sector and not all sectors; void if any bit is 0 in both halves |
| Items | header `(len, ~len, crc)`: `len: u16` counts key and value, with bit 15 set in an appended item; `crc: u32` over `len` without bit 15, key and value. Then key, value and padding. An appended item is followed by a commit unit and a proof unit. A copied item has neither. | see the parser |
| Commit and proof unit | `0x3c5ba5c1` | exact or not |
| Session guard | `0x2cd59a33` | exact or not |

A sector is **ready** if slot 2 or slot 3 is exact, or if slot 1 is exact and slot 3 is not void. Bit 0
of both halves of both patterns is 1, so neither pattern, nor a part of one, is a length pair.
A tombstone is an item with an empty value. `store` rejects an empty value.

The commit unit is a unit of its own, also where header, key and value would leave room for it. With the
commit in the data unit, a simulation with 256-byte units loses values, because a cut unit that verifies at
one open and not at the next cannot be told from a finished one.

**Parser.** From the first unit after the slots, look at the unit at the cursor:
1. It reads erased. If the next two units, as far as the sector goes, also read erased, the items end
   here. Otherwise step over this unit: a cut unit can read erased, and what follows it does not.
2. It holds a length pair in range, and the item fits in the sector. If the unit right after it is an
   exact session guard, it is an item only if its CRC verifies, because this may be the first unit of
   a header that was cut before that guard. In an appended item the commit unit has to be exact as
   well. If all that holds, it is an item: step over it, its commit and its proof. If a guard follows,
   step over one unit. Otherwise the items end here, with an *open* item.
3. Anything else, a guard included: step over one unit.

An item whose CRC does not verify is skipped wherever a value is looked up or copied.

### Phases

Per sector, as open classifies it. Step 1 of open decides which sectors are the log. Whatever a sector's
marker, slots or ready unit read, it is in exactly one phase.

| Phase | Found when | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `free` | not in the log, and ready (of either version) or its marker reads erased | never opened, erased, or left out of a newer mask | erased, then opened | store |
| `opening` | not in the log, not ready, and its marker does not read erased, of whichever version it is | marker programmed | slot 1 exact (becomes `active`); a cut (the next open erases it) | store |
| `active` | the newest sector of the log | slot 1 exact | a newer sector reads ready | store |
| `data` | in the log, but not its newest sector, whatever its slots or its ready unit read | a newer sector reads ready and names it | a newer mask leaves it out (becomes `free`) | store |

**Open**, in order:
1. Read every marker and slot, once. A marker with a foreign `id` whose two pairs are complements returns
   `FormatMismatch`, unless there is a ready sector with an `id` of ours. A cut marker of ours can read
   as a foreign one: with small units as a first pair alone, which is therefore not enough. The
   active sector is the ready sector of version 2 with the highest `seq`. A sector of version 1 counts
   only if none of version 2 is ready, whatever its `seq`: [the upgrade](#upgrade-from-version-1) says
   what the log is then. Two ready sectors of the active one's version with one `seq` return `Corrupt`.
   The active sector and the sectors of its mask, ordered by `seq`, are the log. A named sector without
   a valid marker, or with a `seq` that is not below the active one, returns `Corrupt`. What its slots
   or its ready unit read does not matter any more: the newer mask already took it as ready.
2. If the log is all of version 1, check that its values fit. If they do not, return `NoSpace`.
3. **Confirm** the active sector: unless slot 3 is exact, program slots 2 and 3 where they read
   erased. Do not read them back.
4. **Discard** every `opening` sector: program zeros into its slot 3 if that reads erased, then erase
   the sector. Without the void slot, the start of the erase could complete an undecided slot 1 while
   it damages the copies. The zeros do not go over the marker: if that program is cut, the sector can
   still win at one open, and lose its marker at a later one.
5. If the log holds sectors of version 1, [convert them](#upgrade-from-version-1) and go to step 8.
   If there is no active sector, open the first free sector as an empty store and stop here.
6. Parse the active sector. It is **certain** if there is no open item, everything after the last item
   is a session guard or reads erased up to the end of the sector, and the last item, if it was
   appended, has an exact proof unit.
7. If it is not certain, or if step 3 did not find slot 3 exact, **rewrite** it: compact the active
   sector itself. What the last commit unit reads in the pass that copies its key is the answer. Without
   the rewrite after step 3, every later open that reads slot 3 erased would program it once more.
8. Sum the live bytes. More than [the bound](#compaction-and-capacity) returns `Corrupt`.

A session that ends after its last call returned leaves a certain sector with an exact slot 3, without a
call to close the store. After a cut, an open can find the sector certain because the cut unit happens
to read finished or erased. It then writes nothing, and a later open, at which the unit reads
differently, can still rewrite the sector once. The values are the same either way.

A verify error in open starts it again, at most eight times in all, and then goes to the caller. That
only happens with version 1 items or failing flash. If this call has already confirmed the active
sector, a new start does not program it again, because that would settle nothing, but still rewrites it.

**Append**, for `store` and `remove`:
1. If this session has not yet written to the active sector: with room for two guards and the item,
   program two session guards at the end of the items, without checks. They hold whatever a cut left
   there behind the parser rules above. Without that room, compact.
2. While the item does not fit, compact.
3. Program the item, its commit unit, its proof unit.

**Compact(source)** opens a free sector as the newest:
1. Take the next sector in physical order after the active one that is not in the log. Erase it.
   Program its marker with `seq + 1`.
2. Copy the items of `source` that no newer sector of the log replaces. Tombstones go along unless
   `source` is the oldest sector of the log. Check the CRC and the key of each copy. A bounded table on
   the stack holds the newest valid item of each key. If the sector has more keys than that, each
   pass over it takes the smallest keys above those of the pass before.
3. Program the three slots with the new log: the old one without `source`, plus the new sector.
   Nothing is erased. `source` is free now, and is erased when it is next used.

An append compacts the oldest sector once `sector_count - 1` sectors are in the log, and before that
opens an empty sector without a source.

### Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `state` (`closed`, `failed`, `stale`, `open`) | `init`, `format`, any call on error | every call | single owner |
| `log` (sectors, newest first), `seq`, `append_offset`, `live_bytes` | `init`, `format`, `store`, `remove`, `remove_where`, `purge` | every call | single owner |
| `settled` (this session opened the active sector or put guards in it), `blank` (sectors this session erased and has not used) | as `log` | every call that writes | single owner; cleared by `init` |
| `scratch` (256-byte buffer) | every flash access | the same call | single owner; never held across calls |
| `flash` | `init`, `format` (each takes the backend) | every call | single owner; the backend guards the hardware |

### Events × phases

The only asynchronous event is a power cut, under the fault model above. One row per operation that
can be the last one. "Exact" and "erased" are what the next open happens to read.

| Cut during | Next open | Why the answer stays, also if that open is cut |
| --- | --- | --- |
| session guard | erased or exact: certain. Else rewrite. | a guard decides nothing. The next session puts two more there; of those at least one is a first program, and the parser looks past two units that read erased. |
| first unit of an item | erased: certain. Else rewrite; key reads old. | the item has no commit unit. If the unit is still there later, a guard follows it and its CRC decides. |
| rest of the item | rewrite, key reads old | as above |
| commit unit | exact: rewrite, key reads new. Else rewrite, key reads old. | the caller gets an answer only after the rewrite, the copy is a first program, and the old sector is out of the log |
| proof unit | exact: certain. Else rewrite. Key reads new. | the commit unit completed |
| erase of a free sector | not in the log; erased again before use | the active mask does not name it, or its marker does not read valid |
| marker or copies | `opening`: discard; keys read old | the source and the active sector have not changed |
| slot 1 | exact: active, confirm, rewrite. Else discard. | confirm makes slots 2 and 3 hold it ready, one of them as a first program. Discard makes slot 3 void, a first program, before the erase. |
| slot 2 or 3 | active; unless slot 3 is exact, confirm and rewrite | slot 1 completed, and slot 3 is a pair or erased, which is never void |
| confirm | as before the cut | of slots 2 and 3, one is still untouched or complete |
| rewrite | as for marker, copies and slot 1 | the confirmed sector stays active until the new one is ready |
| void slot | slot 1 exact and slot 3 not void: active, confirm, rewrite. Else discard again. | the copies are still intact, and slot 2 was never programmed |
| erase in discard | marker not valid, or slot 3 void: discard again | an erase that programs first leaves a void slot void until the marker is gone too; for one that does not, see [below](#what-rests-on-unmeasured-behavior) |
| confirm of a version 1 sector | exact or programmed in part: ready, confirm again. Erased: it is discarded, and the log is again the one before it, with the sector that it replaced. | version 1 was cut between the two sectors, and both hold the same values |
| zeros over `~id` before an erase | not ready: discard again. A replaced version 1 sector can also still read ready: free. | the sector is not in the log |
| conversion of version 1 | as for marker, copies and slot 1; the rest is converted then | a version 1 sector outside the log is erased only after confirm; one inside is only read |
| `format` of a usable store | as for marker and slot 1: all old values or none | one slot commits it |

### Entry points × store states

| Call | `closed` (never opened) | `failed` (init returned `Corrupt`, `FormatMismatch` or the `NoSpace` of an upgrade) | `stale` (after a flash error) | `open` |
| --- | --- | --- | --- | --- |
| `init` | run | run | run | run |
| `format` | run; ends `open` | run; ends `open` | run; ends `open` | run; ends `open` |
| `fetch`, `fetch_as` | `NotOpen` | `NotOpen` | reopen (which may repair), then run | run; no flash writes; bytes that fail the CRC are a verify error |
| `visit` | `NotOpen` | `NotOpen` | reopen, then run | call the visitor once per live value |
| `store`, `store_as` with valid value length | `NotOpen` | `NotOpen` | reopen, then run | capacity check (`NoSpace` with no flash writes); append |
| `remove` | `NotOpen` | `NotOpen` | reopen, then run | key present: append a tombstone, never `NoSpace`; absent or removed: no write |
| `remove_where` | `NotOpen` | `NotOpen` | reopen, then run | append a tombstone for each live key that matches |
| `purge` | `NotOpen` | `NotOpen` | reopen, then run | compact the oldest sector once per sector of the log; erase every free sector |

`fetch` returns `null` for an absent key and `BufferTooSmall` for a short buffer; `fetch_as`
returns `LengthMismatch` unless the stored length is `@sizeOf(T)`. A zero-size value or a value
over `max_value_len` is a compile error for `store_as`. `store` returns `EmptyValue` or
`ValueTooLong` for those lengths. For typed reads, callers
choose a type for which the stored bytes are a valid native representation.

`visit` yields the newest valid value for each key in unspecified order. A valid newer
tombstone hides older values. A torn item does not hide an older one. The value slice
borrows the caller's buffer until the visitor returns. A short buffer or visitor error stops
the walk. The visitor and the `remove_where` predicate run in the store's owning context and
must not reenter the store. The predicate returns the same answer for a given key throughout
the call.

`remove_where` returns the number of keys removed. Each tombstone commits independently
using the same append path as `remove`. After an error or cut, any committed removals remain
in effect and the caller can retry the predicate after reopening.

`format` runs steps 1, 3 and 4 of open. If the store is usable, of either version, or the region holds
no ready sector, it opens a free sector whose mask names only itself, which commits the empty store at
one slot, and then erases all other sectors. A cut in those erases leaves old values in free sectors,
where no call reads them. If step 1 returns `FormatMismatch` or `Corrupt`, or if `seq` is at its end,
`format` erases every sector in index order and opens sector 0 with `seq` 1. That is not one commit:
after a cut in it, an open can find anything that the region held, older values of a corrupt store
included. After an interrupted format of either kind, run `format` again to be sure that nothing old is
left.

### Compaction and capacity

`live_bytes` sums the copied size of each key's newest value: header, key and value in whole units.
Tombstones do not count, since they go when their sector is the oldest. With `payload` the sector less
marker and slots, and `max_append` the largest item with its commit and proof units, the store keeps
`live_bytes <= (sector_count - 1) * (payload - max_append)`. A configuration whose bound is below one
`max_append` is a compile error, and so is a key and value above 32767 bytes, the largest length
beside bit 15. `store` refuses exactly the values that would break the bound. Under it, one of the
`sector_count - 1` sectors of a full log leaves room for any item once it is compacted, so an append
ends within `sector_count - 1` compactions. Needing one more returns `Corrupt`. So does a compaction
that would reach the largest `seq`, before it writes; only `format` leads out of that.

The comptime functions `capacity` and `value_size` give the bound and the size of a value for a backend,
key and options. `store_options` and the dataset store use them for their size checks.

`purge` leaves no superseded value and no value of a removed key in flash.

### Costs

For a 4-byte key and an 8-byte value:

| `write_size`, `erase_size` | Marker and slots | One appended item, version 1 → 2 | Items in a sector, version 1 → 2 | Erases per `store` against version 1 |
| --- | --- | --- | --- | --- |
| 4, 4096 | 28 bytes | 32 → 28 bytes | 127 → 145 | 0.9 times |
| 16, 4096 | 64 bytes | 32 → 64 bytes | 127 → 63 | 2 times |
| 64, 2048 | 256 bytes | 128 → 192 bytes | 15 → 9 | 1.7 times |
| 256, 4096 | 1024 bytes | 512 → 768 bytes | 7 → 4 | 1.75 times |

- **First change of a session.** Two guards. A device that makes one small change per boot erases 1.1
  times as often as version 1 with 4-byte units, 3 times with 16-byte, 2.5 times with 64-byte and 3.5
  times with 256-byte units.
- **Open.** After a clean end: no write and no erase. After a cut: at most one erase for the sector that
  the cut was opening, and one compaction. First open of a region without a store: one erase per
  sector that does not read erased at its start, and one for the sector it opens. The upgrade:
  [below](#upgrade-from-version-1).
- **Longest open.** `sector_count` erases plus the copies, and one more erase for each time that a
  verify error makes open start again, seven at most. For three sectors the erases take up to 1.2 s on
  the W25Q16JV (135 ms typical) and 255 ms on the nRF52840, and up to 4 s and 850 ms with all seven. A
  watchdog that runs during `init` must allow for it.
- **Reads.** Open reads about as much as version 1. The upgrade reads the store once more, for its
  check of the room.
- **Programs of one unit.** One, plus at most one for each cut, and for each error that a call returned,
  since its sector was last erased. One cut therefore never takes a unit beyond two, however often open
  starts again. In the upgrade of a store that version 1 has already repaired after a cut, two kinds of
  unit can get more than that:
  - The ready unit that confirm programs. Where version 1 lost a sector to a cut and began a shorter log,
    a sector that it never replaced can have the place and the `seq` of a replaced one. Confirm then
    repeats a finished ready unit, which does no harm. With a cut in confirm that makes three.
  - A unit that version 1 itself programmed again, because a cut program or a cut erase had left it
    reading erased. The zeros over `~id` or the void slot then add one more, usually the third.
- **RAM.** The handle grows by a few bytes, and the table on the stack does not grow. No sector is held
  in RAM. Open and compact each run with one table on the stack, never two. Their deepest call needs a
  few hundred bytes more stack than version 1 with 4-byte units, and up to about 1 KiB more with 64 and
  256-byte units, for the buffers that hold a unit.
- **Code.** 60 to 80 % more than version 1 at `ReleaseSmall`: between 3.5 and 5 KiB more on Cortex-M,
  and less than 6 KiB more on RISC-V. That includes the reader for version 1.

### Upgrade from version 1

The version 1 layout, as the reader needs it, with every field on a `write_size` boundary: the same
marker with format version 1 in the `id`; one ready unit, ready with any programmed bit; items from
the next unit. An item has a 16-byte header `(len, ~len, crc, zero_count, ~zero_count)`, padded, then
key, value, a zero byte and padding. `zero_count` counts the zero bits of the stored CRC, key and
value. The log is the ready sector with the highest `seq` and the physically preceding ones with
contiguous lower ones, at most `sector_count - 1` in all. A ready marker with `seq = 0` records a
format, and opens as an empty store.

The first open converts the whole store before it returns. A sector counts as version 1 only as an
entry of the log that this open read from the markers. That entry goes when the sector is converted, or
when an empty store is opened, and every sector opened after that is of version 2. So when `init` or
`format` returns, the log holds no version 1 sector, and no other call knows that version.
1. **Room**, before anything is written: what is live in each version 1 sector fits in one new sector,
   and all live bytes together keep the bound. Otherwise open returns `NoSpace`. This counts what
   verifies at that moment. An undecided item can verify only later, in the conversion, and then be
   too much. The point on the room below says when that can happen and what follows.
2. **Confirm.** Version 1 programs the ready unit of a new sector, and then erases the sector that it
   replaced. That is the physically following one, with a `seq` lower by `sector_count - 1`. If the
   sector after the newest one is ready and has that `seq`, a cut can have left the ready unit of the
   newest one undecided. So program zeros over that whole unit, unless every bit but the lowest already
   reads zero. The lowest is the one that version 1 programs. The same goes for a format marker, which
   version 1 leaves behind only when a format is cut. In all other cases the ready unit is left alone:
   either something was written after it, or the sector is still empty and changes no value.
3. **Zeros over `~id`.** Until the first sector of version 2 is ready, program zeros over `~id` of a
   sector before erasing it, whatever its marker reads, unless that is a valid marker of version 2. The
   start of an erase can complete a cut version 1 marker, and one lost bit of the erased ready unit
   then makes the sector the newest.
4. **Compact** the version 1 sectors, newest first, until the log holds none: one erase and one copy per
   sector, `sector_count - 1` of each at most.

A cut before the first new sector is ready leaves the version 1 store. A cut later leaves a log of both
kinds, whose version 1 sectors are its oldest, and the next open goes on with what is left. From the
first ready sector of version 2 on, version 1 sectors that it does not name are free, whatever their
`seq`. That holds for the converted ones, and for those that a cut version 1 format left beside its
marker: open leaves them in place, and `format` erases them.

- **Values stay.** Every value that verifies is kept. Once a sector of version 2 names a version 1
  sector, what the ready unit of that one reads no longer matters. An undecided item that version 1
  left behind can verify at one read and not at the next. The check of each copy catches that, and
  open starts again.
- **No way back.** Firmware that knows only version 1 then returns `FormatMismatch` and changes
  nothing. Going back needs a `format`, which drops the values. The format had to change: without a proof
  unit the last item after a clean end cannot be told from a doubtful one, and every open after any
  change would rewrite a sector.
- **A new `write_size`.** A backend that changes its `write_size` with this version declares
  `v1_write_size`, the value for the version 1 `id` and layout.
- **Room.** With 4-byte units each item gets at least 8 bytes smaller, and the bound gets smaller by at
  most 8 bytes for each sector but one. So with up to 16 sectors every version 1 store fits if
  `sector_count - 2` values of `max_value_len` keep the new bound. With two or three sectors they always
  do. With more, a store that holds only a few values can miss the bound if each takes up much of a
  sector. From 256 to 16 bytes every store fits. With 64 or 256-byte units kept, a full sector can
  miss by a few units, and a nearly full store can hold more than the new bound.
  If the check at the start finds this, the version 1 store is unchanged. The way on is firmware with
  version 1, or a `format`, which drops the values.
- **Room that runs out later.** This takes a store that can miss the bound, and a cut that left an item of
  version 1 undecided. The values fit without that item and not with it, and it reads as invalid at
  the check and as valid afterwards. By then the open has written, and version 1 firmware is no way back:
  it returns `FormatMismatch` as soon as the region holds a marker of version 2.
  - `NoSpace` while the log still holds version 1 sectors. A later open goes on if the item reads as
    invalid then.
  - `Corrupt` if the conversion has ended with the item in it. The item no longer changes, so every later
    open returns `Corrupt` too.

  Where no later open succeeds, only a `format` leads out, which drops the values. A store that fits by
  the rule above cannot get here: that rule counts an undecided item like any other.
- **What the upgrade cannot protect.** Version 1 has this weakness on every chip whose erase programs
  first, and open cannot restore what it has lost. After a cut in a compaction, version 1 erases the
  unfinished sector at the next start. A cut early in that erase leaves its marker intact and turns
  a bit of its ready unit to zero: version 1 then takes a sector with missing or damaged copies for the
  newest. If all bits of the block turn equally often and independently, up to 15 % of the cuts at the
  worst moment do that with a 4-byte ready unit, and up to 87 % with a 256-byte one. That moment is
  short, because a few percent of lost bits destroy the marker. Version 2 has no such moment.
  The erase of a superseded sector does no harm in either version, as its `seq` is lower.
  If version 1 itself has started again after a cut in a ready unit, it has erased the replaced sector,
  and the upgrade cannot tell that this unit may still be undecided. If it reads erased before a
  sector of version 2 names that sector, its values are lost, as they are with version 1.
  Version 1 also programs a marker again without an erase if a cut left it reading erased. On a chip
  where that does not settle the marker, it can later read as invalid, with the same loss. If a sector
  of version 2 names the sector by then, open returns `Corrupt` and changes nothing. The values are
  still there, and the next open that reads the marker as valid goes on. But the marker can read as
  invalid for any time, and then only `format` leads out, which drops them.

### What rests on unmeasured behavior

Three questions were measured on the SAMD21 only, and no data sheet cited here answers them for
another part.

| Question | On the SAMD21 | Rests on it |
| --- | --- | --- |
| Does a complete program over a cut one settle it? | only the bits that it turns to zero | nothing in version 2. A marker that version 1 programmed twice, see [the upgrade](#upgrade-from-version-1). |
| Can a cut erase turn ones into zeros? | yes, it programs first | nothing in version 2. The version 1 firmware relies on "no". |
| Does a cut erase clear an undecided bit no later than it disturbs finished ones? | no | nothing |

One assumption is left, about bits and not about their order: the bits of an erase block turn
independently. A cut erase that never programs could make a discarded sector ready again if it turned
a bit back to one in each pair of slot 3, and none in the marker and slot 1 of the same sector. So
could random bits that form a valid marker and slot. Independent bits do either less often than a
random CRC matches.

### Limits

Outside the fault model, so not protected:

- **Three cuts in a row**, without a finished change between them, can lose a value if all three
  hit the same place and the reads fall badly. Three need a third session guard, a parser that
  looks three units past an erased one and for a guard in the two units after a header, and a
  fourth slot, with only slot 1 ignored in a void sector: one more unit in each sector and one more
  per session.
- **The program limits of the part.** Two cuts without a complete erase of the sector between them can
  make three programs of one unit. The nRF52840 allows two per word between erases (`nWRITE`, PS v1.11
  NVMC electrical specification), the EFR32MG24 two per double-word (RM §6.3.12). One cut stays within
  both, but for the two cases of the upgrade under [Costs](#costs): there a unit of a version 1 sector
  can get a third one or more before that sector is erased. The SAMD21 allows eight per row of four
  pages, which two cuts do not exceed: [below](#geometry-of-the-samd21). The W25Q16JV programs "previously
  erased" locations only (Rev H, Page Program 02h), which holds as far as a read can tell, except for
  confirm, the void slot and the zeros of the upgrade, after a cut.
- **A foreign marker by chance.** Two cuts in the first open of a region without a store can, with units of
  16 bytes or more, leave a marker of ours that reads as a foreign one. Open then returns
  `FormatMismatch`. The region holds no value, and `format` leads out of it.
- **A value that contains an image of an item.** After a cut, a value whose own bytes hold a length
  pair, the matching CRC and a commit unit at the places where the parser looks can pass off a part of
  itself as an item. That takes a value made for the purpose.
- **The flash itself.** Wear beyond the rated cycles, retention, disturbance of cells in other
  sectors, writes while the supply is out of range, and a CRC collision in random data. Brown-out
  detection that stops writes in time is the hardware's part.

### Geometry of the SAMD21

The flash of the ATSAMD21G18A has rows of 256 bytes, the unit of an erase, and pages of 64 bytes, the unit of a write
(DS 22.6.2). "DS" is the SAM D21/DA1 data sheet DS40001882L.

**The write unit is a whole page.** A row takes at most eight writes between erases (DS 37.12, note to Table 37-42; the
same in 39.7, 40 and 41). A finished operation of the store writes each unit once. Without a finished change between them,
each cut adds at most one write to a row, for the repair:

| `write_size` | Writes to a row without a cut | With one cut | With two in a row |
| --- | --- | --- | --- |
| 16 | 16, over the limit | | |
| 32 | 8 | 9, over the limit | |
| 64 | 4 | 5 | 6 |

Four cuts in a row reach the limit, and a fifth would go over it. The store covers two.

- **Parts for 105 °C allow four writes** (DS 38.7). The store stays within that as long as no operation is cut. A repair
  after a cut goes over it. Nothing checks the grade of the part, because the device ID does not tell it. Do not use the store on such a
  part if a loss of power during a change is to be expected.
- **The repair writes over pages that are not erased.** DS 22.6.4.3 asks for an erased row first. The store does not rely
  on what such a write leaves. That the write itself does no harm was measured, on one board.

**A sector is eight rows.** The contract asks for one `erase_size`, and any power of two from a row up would be correct:

| `erase_size` | Smallest store for a value of 384 bytes | Values of 384 or of 64 bytes in 4 KiB of flash | In 8 KiB | Longest erase |
| --- | --- | --- | --- | --- |
| 512 | none | none | none | 12 ms |
| 1024 | 4 KiB | 1 or 12 | 3 or 28 | 24 ms |
| 2048 | 4 KiB | 2 or 12 | 8 or 36 | 48 ms |
| 4096 | 8 KiB | none, it is a single sector | 7 or 28 | 96 ms |

The numbers of values are for one-byte keys and the largest `max_value_len` of the two, 384 or 64. 384 bytes are the bond
table of the consumer trace. The marker and the slots take a row of each sector, and each sector but the reserved one also
keeps room for the largest item. Small sectors therefore lose much of the flash to marker and slots, and large ones lose
it to the reserved sector. Two KiB holds the most values of either size in 4 and in 8 KiB. The price is that small values
need 4 KiB at least, where sectors of 1 KiB would allow a store of 2 KiB, and twice the time of an erase.

- **An erase cut between two rows** leaves some rows erased and the others as they were, and only the row at which it was
  cut has undecided bits. That is a mix within one sector, so it is inside the fault model.
- **Interrupts are masked for one row or page at a time**, up to 6 ms, not for the whole sector. The CPU cannot fetch
  from flash meanwhile in any case (DS 22.6.4.1).
- **A region that is wrong does not compile.** `InternalFlash` takes its region at comptime. The region starts and ends on
  a sector, ends within the flash, and starts at or above the end of the flash that the target gives to the linker. A
  bootloader lies below the image, so the last rule covers both. See
  [Storage above the image](samd21.md#storage-above-the-image).
- **A supply that is too low for the CPU has to end in a reset.** The reset state of the chip does not do that at 48 MHz.
  `InternalFlash.init` therefore returns an error if the brown-out detector is off, resets nothing, or acts too late for the
  present clock and wait states. `hal.brown_out.set` gives it a level that does, and an image calls it first, at each start:
  see [Supply](samd21.md#supply). A board with another guard of its supply says so with `.supply_guard = .elsewhere`. The
  backend has no default value, so a store cannot start without either.
- **There is no store of version 1 on this chip.** The store has no option to leave out the upgrade, so its code is in the
  image all the same.

### Timing and endurance

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| nRF52840 word write | 41 µs max | PS v1.11, NVMC electrical specification | `InternalFlash.write` |
| nRF52840 page erase | 85 ms max; `nvmc.erase_page` masks interrupts throughout | PS v1.11, NVMC electrical specification | compaction |
| nRF52840 endurance | 10,000 erase cycles per page | PS v1.11, NVMC electrical specification | ring size |
| W25Q16JV page program | 0.4 ms typ, 3 ms max | W25Q16JV Rev H §9.6 | rp2xxx `Flash.write` |
| W25Q16JV 4 KiB sector erase | 45 ms typ, 400 ms max | W25Q16JV Rev H §9.6 | rp2xxx compaction |
| W25Q16JV endurance | 100,000 program-erase cycles per sector | W25Q16JV Rev H §2 | ring size |
| SAMD21 page write | 2.5 ms max | DS40001882L Tables 37-45 and 37-46, for all device variants | `InternalFlash.write` |
| SAMD21 row erase | 6 ms max, so 48 ms for a sector | DS40001882L Tables 37-45 and 37-46 | compaction |
| SAMD21 endurance | 25,000 cycles per row min, 150,000 typ; 10,000 min in the AEC-Q100 parts of device variant A | DS40001882L Tables 37-43 and 40-39 | ring size |

The worst-case `fetch` scans headers and keys linearly in the item count, starting at the newest sector.
It validates matching items and reads the selected value. Compaction, `visit` and the sum of live bytes
use the table of [compact](#phases) for one sector at a time, and scan the newer sectors once per pass
to discard what they replace. Their reads scale with the item count times the sectors in the log, times
the passes for a sector with more keys than the table holds. `remove_where` walks the same way, and
starts again if an append compacts, because that may move records it has yet to visit. On the SAMD21 a
compaction that fills its new sector takes up to 48 ms for the erase and 80 ms for the 32 pages. Other boards'
parts (Pico 2 W, ESP modules, the XIAO nRF52840's P25Q16H) need their own rows before their backends
claim numbers.

### Consumer trace

| Consumer | Status | Mapping |
| --- | --- | --- |
| BLE bonds for the nRF52840 host | no store in the tree yet | Would match `drivers/src/ble/smp_bond.zig:Nvs`: one key holds the 384-byte bond table; `load` is `fetch` (`null` is an empty table); `save` and `remove` store the edited table, then `purge` in place of NVS purge mode. The store reopens itself after a flash error, so `StorageFailed` is transient. |
| Settings on RP2xxx and ESP | the `kv_store_reset` examples | `fetch_as` and `store_as` of fixed-size records, on ESP in a dedicated data partition |
| Thread settings | `modules/openthread/src/settings.zig`, used by `openthread_cli` on ESP32-C6, ESP32-H2, nRF52840 (`QspiFlash`) and EFR32MG24, and by `thread_ble_commissioning` and `bench_openthread_wifi` on ESP | one store per node, sized by `store_options` |
| Zigbee datasets | `modules/zigbee/src/datasets.zig`, used by the Zigbee examples on ESP32-C6 and ESP32-H2 | rebuild the dense slot index with `visit` and match the dataset key with `remove_where` |

Both size checks count every key at its greatest length. A version 1 store of either consumer holds no
more than that, so with 4-byte units it always [fits](#upgrade-from-version-1).

`store` keeps no reference to caller buffers.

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
- ESP-IDF v6.1.1 NVS (`nvs_page.cpp:Page::mLoadEntryTable`, `nvs_pagemanager.cpp:PageManager::load`)
  repairs at mount: it erases entries whose state or CRC is inconsistent, removes the older duplicate
  of the last item written, and restarts an interrupted page copy from its source. Reused: writes at
  open, the last operation as the only suspect, and the CRC over the bytes that are returned. Changed:
  it marks a bad entry by programming its state bits again, and it keeps an entry that verifies at
  that one read, so an undecided entry stays.
- Zephyr NVS (`nvs.c:nvs_startup`) and ZMS (`zms.c`): delete as a zero-length entry, a reserved
  sector for garbage collection, and in ZMS a cycle counter in the sector header. A record written
  after the copies says that a collection finished. Without it, mount erases the target and collects
  again. Reused: restart from the source instead of finishing a doubtful copy, and erase before use.
  Changed: they take that record from one read at mount and then erase the source, where this store
  first repeats it in further units. Both depend on Zephyr's flash API.
- Rust `sequential-storage`: the model for the upstream draft.
- `drivers/src/base/BlockMemory.zig`: not usable, because its `write` erases first and it has no
  separate program operation.

## Shared patterns

- [Base driver interfaces](base-interfaces.md): backends follow its adapter pattern, but the flash
  contract is a comptime type, not a vtable, because the geometry fixes the layout at compile time.

## Evidence

- `TestFlash` keeps old, new and undecided bits apart. A cut or a late error leaves each bit that the
  operation was changing in one of the three, and only a complete erase settles a bit. Undecided bits read
  as 0, as 1, by chance at each read, mostly one way, or steadily for one boot, and a whole unit can also
  read erased, zero, or as its first or its last program would have left it. A cut erase follows one
  of two orders. As measured: some ones lost, in the header or anywhere, then all zero, then ones
  back in random order. Or zeros to ones only. The model counts the programs of every unit since its last
  complete erase.
- The tests in `drivers/src/kv_store_test.zig` use write sizes 1, 4, 16, 64 and 256, read sizes 1 and 4,
  `sector_count` 2, 3, 5 and 17, and a ready slot of two units. After each cut and error they ask for
  the old or the new value of the affected key, the last value of every other key, and the same answers
  over repeated reads and opens. A follower in the backend, with a parser of its own, checks at every
  open that each sector is in exactly one [phase](#phases), and at every erase, void slot and program of
  zeros that the sector is not in the log. It fails a unit with more programs than one plus the cuts and
  errors since its last complete erase, but for the cases of the upgrade under [Costs](#costs).
  - `every cut of a change, …`, `every cut of the first open` and `every cut of a change of version 1 and
    of the upgrade`: each cut of a call, then each cut of the open after it, then each cut of the next
    change.
  - `random changes, cuts and errors` and `random runs from version 1`: chains with up to two cuts in
    a row, backend errors, and the stores that version 1 left after cuts of its own. The build option
    `-Dkv-store-effort` runs more of them.
  - `two cuts and every reading of the two units`, `a cut header comes back under guards`, `a cut
    compaction, then a cut early in the open` and `an early cut in an erase completes what was cut`: the
    sequences for which the rules exist, with scripted readings.
  - `a sector of version 1 that the active one names …`, `an open that starts again confirms once`,
    `full stores of version 1 …`, `a store of version 1 that does not fit …` and `every full store of
    version 1 is converted …`: the special cases of the upgrade.
  - `format of every region`: `format` over every state that a region can be in, with every cut and with
    changes until each sector had been used again.
  - `a clean end leaves nothing to write`, `every call in every state, and every error`, `a wrong read
    never gives wrong bytes`, `foreign and corrupt regions stay as they are`, `values fit up to the bound,
    also after cuts` and `a table of one key`.
  - `every row of the tables is reached`: fails if the tests before it did not take every row of the
    parser, of the classification, of the entry points and of the events, and every error. It does not
    cover the two checks that only a defect of the store can fail: one compaction more than the bound
    allows, and a copy of version 2 that does not fit.
  - Left out one at a time in a copy of the store, each rule makes at least one of these tests or of
    those below fail: both session guards, both units of look-ahead, the CRC in front of a guard, the
    third slot, confirm and its limit to one per call, the void slot, discard and its exemption of the
    log, the proof unit, both reasons to rewrite, tombstones in compaction, the bound at open, the CRC
    over the returned bytes, and in the upgrade the confirmed ready unit with its condition, the zeros
    over `~id` with their exception, the check of the room, version before `seq`, the foreign `id`
    beside a ready sector, the second pair of a foreign marker and the repeated open.
- The tests in `drivers/src/kv_store.zig` run at write sizes 1, 4 and 256 and `sector_count` 2, 3 and 5,
  with torn bits that stay as left, and count reads and erases:
  - `power cut at every operation`, `backend errors`, `late backend errors`, `purge`: every fault point
    of a store and remove sequence that wraps the ring, with a sampled second cut in the open or the
    purge after it.
  - `cut during first init and format`, `ring not yet full`, `geometry change`, `torn foreign
    marker`, `dirty fresh region`: the paths of `init` and `format`.
  - `capacity`, `sequence maximum rejects compaction before writing`, `init rejects excessive live bytes`,
    `store cuts during two compactions`: the bounds, and that a refusal writes nothing.
  - `init and compacting store read counts`, `live key table overflow`: the cost of a scan, and more keys
    than the table holds.
  - `visit reports only live values after a torn update`, `remove_where resumes after cuts and
    compaction`, `invalid store arguments leave stale flash untouched`, `keys reject nested pointer
    fields`, `torn item with a matching CRC`, `verify program and erase`, `multi-unit native values and
    unaligned caller buffers`.
  - `repro: power cut at every flash unit after every prefix`: the upstream draft's wrapped workload.
- Bits that do not settle were measured on a SAMD21G18A board. Cut row erases and cut page programs,
  of whole pages and of a single bit, left bits that differed from read to read and after further
  resets, and did not settle by themselves. Some read steadily at first and changed later. Complete
  programs of erased pages and complete row erases read steadily. Row erases cut at many moments showed
  the order described under Invariants, and left the rows beside them alone. A second page program
  settled the bits that it turned to zero and no others. The other parts are not measured.
- The host tests of the SAMD21 adapter run the store on the port's flash driver over a model of NVMCTRL. The model has the
  order of a cut erase and the undecided bits as they were measured, and one command in each critical section. It counts
  the writes to each row since its last complete erase, and more than eight fail the test. The tests cut every page write
  and every row erase of a sequence that wraps the ring, and for each of these cuts every one of the open after it, with
  undecided bits that read by chance at each read. A long random run does many changes with up to two cuts in each, never
  puts the flash back, and compares all values after each cut. Longer chains of cuts show the one write that each of them
  can add to a row. The writer of version 1 fails on the same model. `InternalFlash.init` is tested with a detector that
  guards the flash, one that does not, and with the option for another guard.
- `kv_store_self_test` on the SAMD21 has a workload of its own. The watchdog can reset that chip in the middle of a page
  write, although the chip changes the bits within a small part of the driver's call, and the question is whether a reset
  came there and left undecided bits. The test therefore:
  - measures when the watchdog resets the chip, and starts each operation so that the reset comes at a chosen moment of
    it;
  - has a control for page writes and one for row erases, in a row outside the store. It searches for the window: the
    moments between the last reset that leaves nothing of the operation and the first that leaves all of it. The search
    goes outside the driver's call if it finds no edge inside, so an error in the time of the reset moves the window and
    does not hide it. At least two resets inside the driver's call have to leave a part, since only those show that a reset
    stops the chip at work;
  - takes the time of the reset only from starts without USB, and the median of several. The frames of a host change the
    pace of the CPU clock, by which the test counts. After each time on USB it lets the watchdog reset an idle chip once;
  - aims three of four page writes and sector erases of the store into the window. For page writes each result moves the
    aim: later after nothing, earlier after all, and on in the same direction after a part. So the resets go through the
    window from end to end and follow a watchdog whose period drifts. The others are cut at moments from before the start
    to after the end;
  - compares the flash after the reset with what it was before and should become, and reads each word many times with the
    cache off to find undecided bits. It needs 20 partial results of each kind and undecided bits in 10. A fault that
    shows in one of seven of them is then missed in less than one run of 20, since (6/7)^20 is 4.6 %;
  - aims half of the page writes at compactions, which copy three keys that never change, and cuts every other operation
    without a finished change since the cut before;
  - then aims at commit units, and stays at the moment at which the last bit of the unit is open. After each such cut
    it opens the store many times with writes and erases that go to RAM only. This is the control for the repair: the
    key in work has to read old at some of these starts and new at others, after several cuts. A unit that reads as
    complete at times and not at others gets more starts, because one of the answers can be rare. Then the test opens the
    store as a program does, and every later start has to give the same answer;
  - checks after each reset that the key in work reads its old or its new value and every other key its own;
  - counts the writes to each row since its last complete erase, also over resets, and ends at the limit;
  - records the stack that `init` and `store` use and the time they take.
  The shared workload is not used because it cuts at the edges of operations, does not say whether a reset came inside
  one, and needs a journal in a sector of its own and a console.
- That self-test has passed on a Circuit Playground Express with silicon revision D. Every value and every answer was
  kept through resets inside page writes and row erases, which left parts of these operations and undecided bits. The
  control without the repair gave both answers. In an emulator with a model of NVMCTRL and with the times that the board
  showed it passes as well, also when the window or the watchdog is moved, drifts or jitters. There it fails with a
  store that does not repair, and when the model makes a page lose a bit or gives the flash back what it held before a
  finished change. It is inconclusive when the model leaves no undecided bits.
- The self-test leaves the brown-out detector as it finds it, on the board as the chip is delivered, and uses the option for
  another guard. The detector has a [self-test of its own](samd21.md#evidence), which has not run on a board.
- The self-test resets the chip while its supply is good, and a reset is not a loss of power.
- **A real loss of power is not tested on the SAMD21.** The supply then falls while the chip still works on the flash,
  and nothing here shows what that leaves. See [Supply](samd21.md#supply).
- Limits of these tests: three cuts in a row do lose values, and the additions named under
  [Limits](#limits) were tried in simulation only. In the runs from version 1, that version's own opens
  after a cut see steady bits, because with changing ones it loses values itself. Where a bit still
  reads differently later in the boot, version 1 can miscount its live bytes. That boot ends there.
- Port unit tests cover adapter geometry, programs over words that do not read erased, invalid erase
  offsets, initialization failures and flash error propagation. The tests of the Thread settings and of
  the Zigbee datasets run on `TestFlash`. They also convert a version 1 store that holds every record at
  its greatest length, for each configuration in this tree.
- The host tests of the [shared workload](../../examples/shared/kv_store_reset_workload.zig) run in the
  RP2xxx examples' test step. They cover verdict replay, image changes, journal erase for reruns,
  journal erase and start-write failures, the required results of boundary cuts, and the whole workload
  on `TestFlash` at write sizes 4, 16 and 256, with every planned cut reached, the measurement included.
  The same workload runs with power cuts inside the selected operation that leave bits undecided. In
  the mode with cuts between operations the flash has done exactly the planned programs at a cut, and
  no erase at an erase cut.
- The workload has two halves. The first starts from an erased region. The second starts from a store that
  the writer of version 1 makes in the same region, with superseded values and a removed key, and its first
  cut is in the open that converts it.
- When every cut has passed, the workload measures the open and the store without cuts: the time, the
  stack, the programs and the erases of an open that converts a store of version 1, an open with little
  and with much in the active sector, a store that appends and a store that compacts. The open after each
  cut is measured too. Every step has a verdict: the values read back, version 1 refuses the converted
  store, and a clean open changes nothing. Two positive controls go with them. The stack probe has to
  find an array of a known size. When one byte of the newest value reads inverted, the value check has to
  notice it and the store has to return the value before it. The stack figure is the deepest word
  that the run wrote, the call itself and interrupts on the same stack included. It is not an upper bound:
  a frame can hold words that were never written, and another path can go deeper.
- The Pico 2 W, XIAO nRF52840 Sense and ESP32-C3/C6/H2 images use reserved scratch
  with a separate verdict journal. They check every test key on reboot after
  an interrupted store, remove, compaction or upgrade. The program cuts
  include the last slot of a compaction. The journal starts with the running image's CRC-32.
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
  journal before rebooting. The XIAO image starts and restarts only at its `run`
  command, which erases the journal, and only a planned watchdog reset resumes it.
  A soft reset keeps a running watchdog (nRF52840 PS v1.11 §5.3.6.8). The image
  lets that of another program expire first.
- Pico 2 W and ESP32-C3/C6/H2 cut after the selected page or word program returns,
  or before issuing the selected sector erase. Their executable NOR is
  readable on reset. See RP2350 Datasheet §§2.2.2 and 12.14.5, ESP32-C3 TRM
  v1.4 §27.1, and ESP32-C6 TRM v1.2 §28.1. These cuts fall after a program has returned.
  The open after such a cut must then do what the plan says: write nothing after the last program of an
  operation and before the erase of a purge, and repair after every other cut.
  On every board an append must have its new value after a cut at the commit unit or the proof unit, and its
  old value after any earlier one.
- A cut between operations shows that the sequence is right on the chip, not that undecided bits are
  handled. Where the reset falls:

  | Chip | Erase | Program |
  | --- | --- | --- |
  | RP2350 (Pico 2 W) | before the command | after it has returned |
  | ESP32-C3/C6/H2 | before the command | after it has returned |
  | nRF52840, internal flash | can fall inside | between words |
  | nRF52840, external flash | can fall inside the wait for the command, which the flash finishes | the same |
  | EFR32MG24, first region | before the command | after it has returned |
  | EFR32MG24, other regions | inside, swept over the measured erase | swept over the measured program |

  The RP2040 has no such image.
- EFR32MG24 cuts inside operations. Software can abort a page erase or a write at any time, and the erase
  acts on the page in MSC_ADDRB only (EFR32xG24 RM Rev 1.1 §6.3.12). A watchdog reset is a soft reset that
  resets the MSC too (§12.3.11 and Table 12.9), and reads wait after a reset until the flash is available
  (§6.3.6). The manual does not say what a reset leaves of a running erase or program, and the errata have
  no entry for it. The image finds out with pages of its scratch region:

  - WDOG0 runs on HCLK / 1024 (§§8.3.1.17, 26.3.1), so its period and the CPU's cycle counter have the
    same clock. ULFRCO is too slow and too inexact for this. The enable takes a few watchdog cycles
    (§4.2.4.4.5), by which a cut can be late.
  - The image starts the watchdog, waits, and calls the flash driver when the wanted time is left. The
    erase cuts are spread over the shortest erase that this run measured without a cut, and stay further
    from both ends than a cut can be late. The program cuts start a little before the program, because a
    program is about as long as that uncertainty.
  - Retained words say whether the call was made and whether it returned. The next boot reads the page or
    word several times, before the store opens, and logs whether it is old, new (erased) or partial, and
    how many bits changed between the reads.
  - The run fails if no cut fell inside an erase of a page that held data. Program cuts are counted only.
  - A cut inside the program of the commit unit may leave the old or the new value. Every other cut has
    one right result, as between operations.

  On a XIAO MG24 the watchdog reset came while an erase ran, at moments spread over it, and
  the page was completely erased each time. No page or word was left partial or unsteady. So this
  reset did not leave a half-done erase on this chip, and the open after it met only complete
  operations. That says nothing about a loss of power, which also takes the supply of the erase away.
- ESP cut watchdog. The cut is the RTC watchdog (RWDT) stage 0 with a hold of
  0.5 to 16 ms, so the stage-0 action decides whether the next boot is safe:

  | Stage-0 action | RWDT after the reset | Next boot | Reset cause |
  | --- | --- | --- | --- |
  | core reset | still armed: the RTC domain is not reset, and the stages loop back to stage 0 | on an ESP32-C3 a reset loop in ROM, before the app can disable it | 0x09 |
  | system reset | reset with the RTC peripherals; flash boot protection takes over | normal | 0x10 |

  C3 TRM v1.4 §§12.2.2.2 and 12.2.2.4 and Table 6.1-1, C6 TRM v1.2 Table 15.2-1,
  §15.2.2.4 and Table 8.1-1, H2 TRM v1.2 Table 14.2-1, §§14.2.2.4 and 7.1.3 and Table 7.1-1. The reset
  loop is a measurement on the ESP32-C3 only. The images use a system reset, and a comptime check
  rejects any other reset action in the cut stages. Prior art: flash boot
  protection itself; ESP-IDF v6.1.1 `esp_panic_handler_enable_rtc_wdt`
  (`components/esp_system/panic.c`), which uses the same stage-0 action; and
  `hal.wdt.C6_SleepGuard`. `selftest_rwdt` keeps a core reset because its 2 s
  hold outlasts the boot to `disable_at_boot`. Any RWDT system reset, such as
  one from a host tool, therefore resumes a journal with a pending cut.
- The nRF52840 watchdog cannot be stopped or given another timeout once it runs (PS v1.11 §6.36). So the
  XIAO image uses one watchdog with one timeout for both the cuts and the way back from a hang, and starts
  it before the HAL in every boot. For a cut it reloads the watchdog, waits until only the delay of the
  cut is left, and then plans the reset in retained RAM. Any other reset ends in the UF2 bootloader, which
  the image asks for in advance, so no code has to run after a hang with interrupts masked. The state
  table is in [`kv_store_reset_guard.zig`](../../examples/nordic/nrf5x/src/kv_store_reset_guard.zig),
  which has host tests. A command of the image proves it on the board: it hangs with interrupts masked.
  The image writes no flash before a command, and can send the regions of the test to the host and
  write them back. It enters the bootloader by a reset of the watchdog, also after a panic, because a soft
  reset would leave the watchdog running under the next application.
- The XIAO plans the reset before the selected operation. The shortest delay
  exceeds the internal flash word-program limit, so these
  program cuts occur between words. A reset can overlap an internal page
  erase. See the nRF52840 Product Specification v1.11 for [WDT CRV and reset
  behavior (§6.36)](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/wdt.html)
  and [NVMC `t_WRITE` and `t_ERASEPAGE` (§4.3)](https://docs.nordicsemi.com/r/bundle/ps_nrf52840/page/nvmc.html).
  The QSPI sweep can interrupt the MCU's wait for external page program or
  sector erase (nRF52840 PS v1.11 §§6.19.2, 6.19.4). An external NOR operation already
  issued keeps running across the MCU watchdog reset. See the P25Q16H
  Datasheet [§5.4 and §§10.20, 10.26](https://files.seeedstudio.com/wiki/github_weiruanexample/Flash_P25Q16H-UXH-IR_Datasheet.pdf).
  The host flash model covers torn and undecided bits on power loss.

## Open questions

- **The write unit on RP2xxx.** With whole pages a sector holds 4 small values instead of 7, and a store
  erases 1.75 times as often. Recommended: 16-byte units, before firmware with version 2 is released.
  The unit is part of the `id`, so any change of it makes existing stores foreign. The upgrade from
  version 1 converts them anyway, with `v1_write_size = 256`. Once stores of version 2 with whole pages
  exist, it needs a second converter and a second one-way step. The choice, for a 4-byte key and an
  8-byte value in a 4 KiB sector:

  | Unit | Bytes per item | Items per sector | Programs per `store` | Erases per 1000 `store` calls |
  | --- | --- | --- | --- | --- |
  | version 1, 256 | 512 | 7 | 2 | 143 |
  | 256 | 768 | 4 | 3 | 250 |
  | 16 | 64 | 63 | 4 | 16 |
  | 4 | 28 | 145 | 7 | 7 |

  - The part allows it: Page Program takes 1 to 256 bytes, and a partial page has no effect on the
    other bytes of the page (W25Q16JV Rev H, Page Program 02h). `QspiFlash` and the ESP backend
    program 4 bytes of a page the same way.
  - 16 rather than 4: newer Winbond parts keep an ECC per aligned 16 bytes and turn it off for a group
    that is programmed twice between erases (W25Q64PW Rev D §6.6). Each program also takes the page
    program time whatever its length.
  - The boot ROM does not offer it: `flash_range_program` takes whole pages on both chips (RP2040
    Datasheet §2.8.3.1.3, RP2350 Datasheet §5.4.8.11), and so does `flash_op` (§5.4.8.9). A page padded with
    `0xFF` programs locations that are not erased.
  - What it takes in `port/raspberrypi/rp2xxx/src/hal/flash.zig`: one more function in RAM beside
    `_range_program`, with the same way out of and back into XIP. In between it sends Write
    Enable (06h), Page Program (02h) and Read Status (05h) until the part is no longer busy, through
    the SSI data register on RP2040 and `DIRECT_TX`/`DIRECT_RX` on RP2350 (§12.14.5). The existing `cmd`
    does the first for one command, on RP2040 only. Neither it nor pico-sdk 2.2.0
    `hardware_flash/flash.c:flash_do_cmd` can do this as it is: both return to XIP after every command,
    while the part would still be busy. Interrupt masking and the rule about core 1 and DMA stay as
    for a whole page. It needs its own review, and a run on an RP2040 and an RP2350 board.
- nRF52840 BLE: pairing completes inside a connection, and an 85 ms erase with interrupts masked
  is longer than a connection event. The host must defer the bond save or use partial erase
  (`ERASEPAGEPARTIAL`). NVMC writes also disable the power-fail comparator (anomaly 242).
