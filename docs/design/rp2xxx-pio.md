# RP2xxx PIO

Covers: port/raspberrypi/rp2xxx/src/hal/pio.zig, port/raspberrypi/rp2xxx/src/hal/pio/, port/raspberrypi/rp2xxx/tools/regen-pio-headers.sh, port/raspberrypi/rp2xxx/tools/pio-corpus.py, port/raspberrypi/rp2xxx/tools/pio-hwtest/, port/raspberrypi/rp2xxx/src/hal/cyw43_pio_spi.zig, port/raspberrypi/rp2xxx/src/hal/cyw43439_pio_spi.zig, examples/raspberrypi/rp2xxx/src/pio_selftest/

## Purpose

`hal.pio` assembles PIO programs at compile time and runs them on the RP2040 and RP2350. It
allocates state machines (SMs) and instruction memory, configures and controls SMs, and exposes
their FIFOs, interrupt lines and DMA request numbers. It has no driver for any protocol, installs
no interrupt handler and owns no DMA channel; those belong to the client.

"40DS" and "50DS" are the RP2040 and RP2350 datasheets, as in the code comments.

## Code map

- `port/raspberrypi/rp2xxx/src/hal/pio.zig`: the public names, `assemble`, `num`, `default_config`
- `port/raspberrypi/rp2xxx/src/hal/pio/common.zig:PioImpl`: the methods both chips share, the
  loader and the software record of what is allocated
- `port/raspberrypi/rp2xxx/src/hal/pio/rp2040.zig`, `rp2350.zig`: the `PIO` enum of each chip, its
  shift options, and on RP2350 the GPIO window, RX FIFO random access and cross-block control
- `port/raspberrypi/rp2xxx/src/hal/pio/runtime.zig`: register values, masks and checks as pure
  functions, so host tests cover them
- `port/raspberrypi/rp2xxx/src/hal/pio/registers.zig`: writes to registers with set, clear or
  write-1-to-clear semantics
- `port/raspberrypi/rp2xxx/src/hal/pio/exec.zig`: sequences that inject instructions into a stopped
  SM (scratch registers, pins, pin directions, TX drain)
- `port/raspberrypi/rp2xxx/src/hal/pio/assembler.zig` and `assembler/`: tokenizer, expression
  parser, encoder and their tests
- `port/raspberrypi/rp2xxx/tools/regen-pio-headers.sh`: regenerates the expected results from
  pico-sdk's `pioasm`
- `examples/raspberrypi/rp2xxx/src/pio_selftest/selftest.zig` and
  `port/raspberrypi/rp2xxx/tools/pio-hwtest/`: on-target self-test and its host runner

In-tree clients are the two CYW43 SPI drivers (`port/raspberrypi/rp2xxx/src/hal/cyw43_pio_spi.zig`
and `cyw43439_pio_spi.zig`) and the examples.

## Invariants

- **Shared registers are never read, modified and written back,** with one exception. CTRL, INTE,
  INTF and INPUT_SYNC_BYPASS change through the atomic SET and CLR aliases (40DS §2.1.2, 50DS
  §2.1.3), so two cores or an ISR cannot undo each other's bits.
- **The exception is cross-block control on RP2350,** which needs one plain CTRL write that carries
  this block's enables and the neighbour masks. It holds the resource lock, but `sm_set_enabled` and
  the mask variants do not take that lock. The caller must make sure that nothing else enables or
  disables an SM of that block during the call.
- **IRQ and FDEBUG are write-1-to-clear** and are written with only the wanted bits (40DS §3.7, 50DS
  §11.7). A read-modify-write would clear every pending flag.
- **Several SMs start on the same cycle through one store.** `enable_sm_mask_in_sync` enables them
  and restarts their dividers in a single write (40DS §3.7, 50DS §11.7, CTRL). They stay in step
  only if their dividers are equal.
- **Injected sequences need a stopped SM.** The mask and consecutive-pindir helpers save PINCTRL and
  EXECCTRL, inject `set` instructions with side-set and OUT_STICKY off, and restore both. Every
  other injection (`sm_exec_set_pindir`, `sm_exec_jmp`, the scratch setters, `sm_drain_tx_fifo` and
  the `jmp` in `sm_init`) runs under the SM's own side-set configuration, so a program with
  mandatory side-set also drives its side-set pins to 0.
- **`sm_exec_set_x` and `sm_exec_set_y` also need an empty TX FIFO that nothing else writes, and
  leave the OSR empty.** The value goes through that FIFO, so they do not work with the FIFOs joined
  for RX. They turn autopull off for the sequence, because `pull` does nothing with autopull on and
  a full OSR (40DS §3.4.7.2, 50DS §11.4.7.2). With autopull on, the empty OSR makes the next `out`
  pull fresh FIFO data; both CYW43 drivers depend on that. Without autopull, the program has to
  `pull` first.
- **`get_regs` checks the chip in Debug builds.** Every register access goes through it. It asserts
  the PIO version in DBG_CFGINFO, on both chips.
- **`sm_drain_tx_fifo` needs the SM and its DMA stopped.** It keeps the RX FIFO. Unless the TX FIFO
  was already empty it also changes the OSR, which holds the last drained word when autopull is off.
- **`sm_write` and `sm_read` do not check the FIFO.** `sm_blocking_write`, `sm_blocking_read` and
  `sm_exec_wait_blocking` wait without a timeout.

## Assembler

**It accepts pioasm's language, not a dialect.** Grammar, operator precedence, 32-bit signed
arithmetic, keyword case and rejected programs follow the pico-sdk release pinned in the port's
`build.zig.zon`. The reference is `pioasm` itself, run by the regeneration script, rather than a
reading of its grammar. Known differences:

- `.pio_version` defaults to the target chip's version (0 on RP2040, 1 on RP2350) instead of
  always 0, so that an RP2350 program does not need the directive. The regeneration script passes
  pioasm the version explicitly.
- `.mov_status irq` in a version 0 program is an error. pioasm accepts it, but only RP2350 has it.
- A `%` anywhere a token can start opens a code block, which is skipped up to `%}`. pioasm requires
  the `{`, so a stray `%` that it rejects can swallow source here.
- `.pio_version 1` on RP2040 is an error. pioasm has no target chip.

**The output is data.** `assembler.Program` holds the instruction words, one relocation entry per
word, wrap, side-set, origin, public labels and defines, and the configuration directives. It has no
pins and no register values. `default_config` turns the directives into an SM configuration, so a
client that wants something else can start from the same program. Its wrap addresses are
program-relative and its pin ranges start at GPIO 0: a client that calls `sm_init` itself adds the
load offset to the wrap addresses and rebases the ranges with `PinMapping.with_base`.

**Addresses stay program-relative.** Jump targets, `wrap`, `wrap_target` and labels count from the
start of the program, whatever `.origin` says, as in pioasm. The loader adds the load offset to
`jmp` instructions but not to a jump written as `.word`. A client that jumps into a loaded program
adds the offset that the loader returned.

**Errors are compile errors** that show the source line and a caret. `assemble` sets its own
comptime branch quota for ordinary programs. The token, define and program counts have limits
(`tokenizer.Options`, `encoder.Options`) that the caller can raise through `AssembleOptions`. A
program is always limited to 32 instructions and 32 labels, and an expression to 32 operators
and operands together.

## Resources

Allocation is recorded in software, per PIO block: a 32-bit mask of used instruction slots and a
4-bit mask of claimed SMs. The hardware has no such record.

- Every change to the record, and every load or clear, happens under
  `port/raspberrypi/rp2xxx/src/hal/multicore.zig:Spinlock.pio` with local interrupts disabled. Both
  cores and ISRs can therefore claim and load. Interrupts are disabled first, because an ISR that
  spun on a lock held by the code it interrupted would never return.
- On RP2350 the same lock covers GPIOBASE changes and cross-block control. It does not serialize SM
  configuration or FIFO access: one owner at a time uses an SM.
- `get_instruction_memory` returns a raw pointer. Writes through it take no lock and are not
  recorded.
- A claim is a convention between clients. No SM method checks it, and `sm_init` on an unclaimed SM
  works.
- A program with an `.origin` loads only there (`.origin -1` means none, as in pioasm). For any
  other program, `add_program` takes the lowest free range and `add_program_at_offset` the caller's
  offset.
- `remove_program` checks that the slots are in use, not that they hold that program. The caller
  passes the offset it got from the load, and first stops every SM that runs the program.
- `clear_instruction_memory` drops every program in the block, whoever loaded it, and fills the
  memory with self-jumps as pico-sdk does. The caller first stops all four SMs. Their claims remain.

## Configuration and start

`sm_load_and_start_program` does the common sequence: `default_config`, the caller's overrides, the
check of pin counts against the program, load, `sm_init`. It returns the load offset. If
`sm_init` fails, the program is removed again.

**Despite its name it leaves the SM disabled.** The caller sets up pins and FIFOs and then calls
`sm_set_enabled`, or enables several SMs together.

- A null `clkdiv` or `shift` keeps the program's own default; `shift` replaces the whole shift
  configuration, the RP2350 `in_count` included, and no check compares that with the program's
  `.in`. Each `exec` field is overridden on its own. `pin_mappings` always replaces the defaults, so
  a program that declares pins needs them from the caller.
- Wrap overrides are relative to the program, and the loader adds the offset. A sum above 31 is
  `error.InvalidWrap`, and the program is removed again. In a direct `sm_init` call, `exec.wrap` and
  `exec.wrap_target` are absolute addresses.
- The side-set pin count must match the program. The check does not cover `exec.side_set_optional`
  and `exec.side_pindir`: overriding them against the assembled encoding is the caller's error.
  `.set`, `.out` and `.in` counts must match when the program declares them; `.in` can be met by a
  range (`in`) or by a base pin alone (`in_base`), not both.
- The assembler accepts a FIFO level up to 31 in `.mov_status`, as pioasm does. `default_config`
  returns `error.UnsupportedConfig` above 15.
- `sm_init` stops the SM, writes its configuration, clears its FIFOs and debug flags, resets its
  internal state and its divider, and sets its start address. The SM stays disabled. It does not
  clear PIO IRQ flags.
- `clkdiv_from_hz` rounds the divider down, so the SM runs at the requested rate or slightly faster.
  Zero, a rate above the system clock, or a rounded divider above 65536 is
  `error.InvalidFrequency`.

## Interrupts and DMA

Each block has two system interrupt lines. `InterruptSource` names a source by meaning:
`rx_not_empty(sm)`, `tx_not_full(sm)` or `flag(n)`. RP2040 routes flags 0 to 3, so its flag type is
`u2`; RP2350 routes all eight. Enable, force and status take a line and a source.

Two things are easy to confuse. `force_irq_flags` sets the flags that programs see with `wait irq`,
while `set_interrupt_forced` raises a system interrupt and does not touch those flags. FIFO sources
follow the FIFO level, so a handler clears them by reading or writing the FIFO, or masks the source.
A forced source stays raised until it is unforced. Only flags are cleared with `clear_irq_flags`.

`irq_number` and `sm_dreq` give the numbers for the interrupt controller and for DMA, so a client
does not compute them.

## RP2350 only

`set_gpio_base`, `claim_sm_and_add_program_for_gpio_range`, `sm_rxfifo_get`, `sm_rxfifo_put`,
`enable_in_sync`, `disable` and `clkdiv_restart` do not exist on RP2040, so using one there is a
compile error.

**GPIO window.** A block reaches 32 consecutive GPIOs, from 0 or from 16 (50DS §11.7, GPIOBASE).
Methods that configure an SM's pins take real GPIO numbers and translate them. `gpio_init` selects
the pin's function. It does not check the window, and it panics for GPIO 30 and above on a board
without `has_rp2350b`. Masks passed to the mask methods are relative to the window.

- `set_gpio_base` refuses while the block has a program loaded or an SM claimed. An SM driven only
  through injected instructions also holds pin configuration relative to the old base, so an empty
  instruction memory is not enough. The record is all that is checked: an SM used that way without a
  claim can have the window moved under it.
- `claim_sm_and_add_program_for_gpio_range` picks a block, a window, an SM and an offset in one
  locked step. It takes the first block, in order, that has room and whose window fits or can be
  moved. Only a block with nothing loaded or claimed can be moved, so PIO0 may be moved although
  PIO1 already fits.
- The loader rewrites absolute `wait gpio` instructions for the window, as pico-sdk does, and
  refuses a program that waits on a pin the package lacks or that is outside the block's window. The
  rewrite looks at the encoding, so it also changes such an instruction written as `.word`. The
  window check uses the pin number in the source, so a `.word` gets only the package check.
- GPIO 30 to 47 need a board that declares `has_rp2350b`; other boards are treated as RP2350A.

**RX FIFO random access.** `sm_rxfifo_get` works only in put-only mode and `sm_rxfifo_put` only in
get-only mode; otherwise they return `error.InvalidFifoMode` (50DS §11.4.8.2, §11.4.9.2). These
modes exclude autopush (50DS §11.5.4.1) and FIFO joining (50DS §11.7, SHIFTCTRL).

**Cross-block control.** `enable_in_sync`, `disable` and `clkdiv_restart` take an SM mask per block
and act on all of them with one CTRL write. The blocks need the same security attribution
(50DS §11.7, CTRL).

**Erratum RP2350-E9.** On A2 silicon an input that relies on the internal pull-down needs an
external resistor of at most 8.2 kΩ, because a PIO program cannot switch the pad controls
(50DS §D.5.1). The HAL documents this at `gpio_init` and does not work around it.

## Prior art

- pico-sdk `pioasm` and `hardware_pio`: the assembler's reference, and the model for the self-jump
  fill, the `wait gpio` rewrite and pin setup by injected `set`. This HAL differs in returning
  errors in places where the SDK asserts, such as removing a program that is not loaded, and in
  checking pin counts against the program.
- [RP2350 SHA-256 accelerator](rp2350-sha256.md): another allocated RP2xxx block. It leases the
  whole engine to one holder with a boot lock, where PIO allocates parts of a block.

## Shared patterns

- [CYW43439 Wi-Fi lifecycle](cyw43439-wifi.md): the largest client. It keeps its SM, program and
  pins across a chip restart.
- [RP2xxx low power](rp2xxx-low-power.md): its self-test uses the same host runner.

## Evidence

- Assembler output equals pioasm's: `comparison_tests.zig` for whole programs, `corpus_tests.zig`
  for short accepted and rejected ones, both in `port/raspberrypi/rp2xxx/src/hal/pio/assembler/`.
  `regen-pio-headers.sh --check` fails when a committed expectation is stale. It needs CMake and a
  C++ compiler, and CI does not run it.
- Version rules: `version one instructions diagnose on RP2040 and explicit v0` in
  `assembler/version_tests.zig`.
- Locking and bookkeeping: `loads removals clears and claims each hold one resource lock` in
  `common.zig`. Release after a failed start: `failed initialization releases instruction memory`
  in the same file.
- Write-1-to-clear and alias writes: the tests in `registers.zig`.
- Scratch setup followed by FIFO output: `scratch initialization followed by FIFO output sends the
  command word` in `exec.zig`.
- GPIO window rules: `GPIOBASE changes reject every claimed SM even without loaded instructions` and
  the `GPIO program selection` tests in `runtime.zig`.
- RP2350-only names are absent on RP2040: `RP2350-only PIO methods are absent on RP2040` in
  `pio.zig`.
- Hardware: `pio-selftest`, on a Seeed XIAO RP2040, a Seeed XIAO RP2350, a Pico 2 W and a Waveshare
  RP2350-PiZero (RP2350B). It covers loading, interrupts, DMA, synchronized starts and pin helpers,
  and on RP2350 the GPIO window, RX FIFO random access and cross-block control. On the RP2350B it
  uses GPIO 32 to 39.

## Open questions

- GPIO 30, 31 and 40 to 47 and the Debug version check are untested on hardware.
- No test has both cores contending for the resource lock.
- `cyw43_pio_spi.zig:init` does not release its state machine when a later step fails, unlike
  `cyw43439_pio_spi.zig:init` ([#247](https://github.com/valthon/microzig/issues/247)).
