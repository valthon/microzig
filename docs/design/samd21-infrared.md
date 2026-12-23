# SAMD21 infrared

Covers: drivers/src/ir/nec.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon
errata DS80000760M, both for device variant A. Times are at the nominal 48 MHz unless said otherwise.

## Purpose

The one protocol is NEC: 32 bits, address and command. Repeat frames and other protocols are left out. The
protocol is a portable module without hardware, `drivers/src/ir/nec.zig`.

## Code map

- `drivers/src/ir/nec.zig`:
  - `Frame{ address: u16, command: u8 }`.
  - `encode(Frame, *[max_units]bool) usize`: one entry per unit of 562.5 µs, true for carrier.
  - `Decoder.feed(mark_us, period_us) ?Frame`, `Decoder.reset`, `Decoder.is_receiving`. `period_us` runs from
    the start of a mark to the start of the next. `is_receiving` is true from a header to the last bit.

## The NEC protocol

A header of 16 units carrier and 8 units without, 32 bits with the lowest first, and a stop mark of one unit.
A 0 is one unit on and one off, a 1 one unit on and three off. The bits are the address and its complement, or
a 16-bit address, then the command and its complement. A new frame starts at the earliest 108 ms after the
last.

The decoder takes a bit from the *period*, not from the space: receiver modules stretch marks at the cost of
spaces, and the period does not change by that.

| Interval | Nominal | Accepted | Why |
| --- | --- | --- | --- |
| Header period | 13.5 ms | 10.8 to 16.2 ms | ± 20 %: the clock of this chip can be 6 % slow (DS Table 37-52), and the sender's is unknown |
| Header mark | 9 ms | 7.2 to 10.8 ms | same |
| Header space | 4.5 ms | 3.6 to 5.4 ms | same. A repeat frame has 2.25 ms and is therefore no header |
| Bit 0 | 1.125 ms | 0.9 to 1.35 ms | same |
| Bit 1 | 2.25 ms | 1.8 to 2.7 ms | same |

If the second byte is the complement of the first, `Frame.address` is the first byte alone; otherwise it is
both bytes, low byte first. The encoder writes an address below 256 with its complement. A 16-bit address whose
high byte is the complement of the low one has the same bits, so it comes back as the low byte alone.

A header is recognized at any time. If a frame breaks off and a new one follows, the new one is not lost.

## Prior art

- `drivers/src/input/debounced_button.zig`: the shape of a pure decoder fed by a caller.

## Evidence

Host tests of `nec.zig`: every address and every command goes through `encode`, intervals and `Decoder`; the edges
of each window; a stretched mark; a wrong check byte; a repeat frame; a frame that breaks off at each bit,
followed by a good one; noise before a header.
