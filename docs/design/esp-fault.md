# ESP fatal faults and restart

Covers: port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/cpus/esp_riscv/fault.zig, port/espressif/esp/src/hal/radio/fatal.zig, core/src/microzig.zig

## Purpose

What an Espressif RISC-V image (C3, C6, H2, P4, S31) does when it cannot go on: a CPU exception or
an interrupt without a handler, a Zig panic, a radio fail-stop, or an assertion of a vendor radio
library. The image prints where it failed and restarts the chip, or halts when the application
chose that. A second fault on the way cannot nest.

It does not detect a program that hangs without a fault; that is a watchdog's job. It writes no
core dump. An application's own exception handler keeps receiving every exception until it calls
`prepare_panic`, including the illegal instruction that ends a panic under `std.debug.no_panic`. Such
a handler must not return from an exception it did not resolve.

## Code map

- `port/espressif/esp/src/cpus/esp_riscv/fault.zig:entry`: naked trap entry of every trap without a
  handler.
- `port/espressif/esp/src/cpus/esp_riscv/fault.zig:last_resort`: naked trap entry while a fault is
  being reported.
- `port/espressif/esp/src/cpus/esp_riscv/fault.zig:stopped`: trap entry that jumps to itself.
- `port/espressif/esp/src/cpus/esp_riscv/fault.zig:Console`: polled output to UART0 and USB
  Serial/JTAG, moved here from the radio fail-stop.
- `port/espressif/esp/src/cpus/esp_riscv/fault.zig:finish`: ends every completed report.
- `port/espressif/esp/src/cpus/esp_riscv.zig:prepare_panic`: first step of a Zig panic.
- `port/espressif/esp/src/hal/radio/fatal.zig:stop`: the radio fail-stop.

## Invariants

- **No nesting.** Before a fatal path does anything that can fault, it points the trap vector at a
  later stage. Stages only go forward: running, reporting, last resort, stopped. Each stage is
  entered at most once, and the stopped stage is one jump to itself in RAM.
- **A stage starts on a 256-byte boundary.** `mtvec` on C3, C6 and H2 drops the low 8 bits of an
  address, so a vector with less alignment would send a trap into other code. The RAM placement check
  verifies the three vectors in each image it reads.
- **Its own stack.** A trap without a handler never uses the stack of the interrupted code or the
  interrupt stack, because either can be the cause. The fault stack is static RAM and not adjacent
  to code.
- **No flash.** Everything from `entry` to the restart runs from RAM and reads only RAM constants, so
  a fault with the flash cache off gets its report. The [RAM placement check](esp-ram-placement.md)
  walks both entries, `stopped` and `finish` in ReleaseSmall HP images.
- **No dependency on application state.** The report takes no lock, does not call `std.log` and does
  not use the RTOS, a timer interrupt or a ring buffer. It needs only the two output peripherals and
  the ROM delay.
- **The watchdog runs first.** With `.restart`, every fatal path arms the RTC watchdog for a system
  reset before it reports anything, and no report feeds it. A trap while it is being armed reaches
  `last_resort`, which arms it once more. Whatever the report does then, a stalled logger or a reset
  request without effect included, the chip restarts within the watchdog's time. Only a chip on which arming the watchdog itself
  traps can stay in `stopped`.
- **Bounded output.** The shared console waits for each output at most one second in total per
  report, however the waits are spread. After that it drops every byte that the output cannot take
  at once. A missing USB host or a slow or held UART therefore cannot use up the watchdog's time.
- **The first cause is printed first.** Registers are read before any call that could trap.
- **The report claims only what it knows.** It names the interrupt stack only when that stack is
  enabled and the interrupted stack pointer lies in it, and it prints stack words as words.
- **One way out.** Every report on core 0 that completes ends in `finish`: `microzig.panic`,
  `entry` through `report`, the radio fail-stop and the vendor assertions. A report that traps ends in
  `last_resort` or `stopped` instead, and a bench image that repeats its verdict does not end.
- **The application chooses** restart or halt with `microzig.options.cpu.on_fatal`. The default is
  `.restart`. `.halt` arms no watchdog and promises only that the chip does not run on: interrupts
  are masked and the core stays where the report ended. With a logger that waits forever, that place
  is the logger. With `.halt`, any watchdog the application started can still end the halt.
  With `.restart`, both `arm` and `last_resort` take over the RTC watchdog, replacing its deadline
  and stage actions. Independent watchdogs keep running under either policy and can cut a report short.

## Design tables

### Stages

| Stage | Trap vector | Stack | Entered by |
| --- | --- | --- | --- |
| Running | the vector table | task or interrupt stack | startup |
| Reporting | `last_resort` | fault stack, or the panicking code's own stack | `entry`; `prepare_panic` uses `entry` as its vector, not `last_resort` |
| Last resort | `stopped` | none | a trap while `entry`, the radio fail-stop or `finish` runs |
| Stopped | `stopped` | none | a trap in `last_resort` |

`microzig.panic` reports on the panicking code's stack through the application's `std.log`, which can
fault or wait forever. An application without a logger (`microzig.no_op_log`, or a build in which
the panic handler does not log) would lose the message, so there the port prints the message and the
address of the panic through the shared console. An application with a logger gets the message only
through that logger, wherever it leads. Before the first message, `prepare_panic` points the
vector at `entry` so a fault gets a report on the fault stack. With `.restart` it also arms the RTC
watchdog to end a stalled report.

### Events by stage

| Event | Running | Zig panic reports | `entry` reports | Last resort |
| --- | --- | --- | --- | --- |
| Exception without a handler | `entry` | `entry` | `last_resort` | `stopped`; with `.restart` the watchdog ends it, unless arming it is what trapped |
| Exception with the application's handler | the handler | `entry` | `last_resort` | as above |
| Interrupt | its handler, or `entry` | masked; if the application's logger unmasks it, `entry` on C3, C6 and H2, its handler on P4 and S31 | masked | masked |
| `microzig.panic` | report, `finish` | `finish` | not called | not called |
| `std.debug.no_panic` (an illegal instruction) | as the two rows above | `entry` | `last_resort` | as above |
| Radio fail-stop | vector to `last_resort`, arm only for `.restart`, report, `finish` unless repeating a bench verdict | `finish` | not called | not called |
| The report waits forever | not applicable | `.restart`: watchdog; `.halt`: stays in the logger | cannot happen, the console is bounded | not applicable |
| The reset request has no effect | not applicable | watchdog | watchdog | watchdog |
| Vendor assertion | report line and BLE function or Wi-Fi/libc file when supplied (address if unreadable), then `finish` | `finish` without assertion output | not called | not called |

A panic inside a panic is known by `mtvec`: it already holds `entry` or `last_resort`. Neither is
ever installed while an image runs normally, on CLIC chips too, where `mtvec` normally holds
`clic_exception_entry`. `stopped` runs no code that could panic. The register reads back with its
mode in the low bits, which the test masks. The test compares against these two addresses and not
against the normal value, which differs by chip and by application. A nested panic goes straight to `finish`, so the
first message stays the last thing printed.

### `entry`

On C3, C6 and H2 an interrupt enters at an offset of four bytes per line from `mtvec`, so `entry` begins
with a jump for each line. The later stages run no application code, so interrupts stay masked in
them.

1. `mscratch` receives the interrupted stack pointer. The nesting mark that it normally holds is
   lost, which is allowed because nothing returns from here.
2. The stack pointer moves to the top of the fault stack, all integer registers are stored there and
   the vector changes to `last_resort`. No instruction before that change can trap while RAM is
   readable.
3. With `.restart`, the RTC watchdog is armed. A trap before this step is done reaches
   `last_resort`, which arms the watchdog and requests the reset itself.
4. The report: cause, `mepc`, `mtval`, `mstatus`, the integer registers, whether the interrupted
   stack pointer lies in the interrupt stack, and up to 64 words from that stack pointer when they
   lie in internal RAM. The words are raw stack content. Return addresses are among them, beside
   locals and old values, and the innermost caller of a leaf function is only in `ra`.
5. `finish`.

CLIC chips read the cause from the same CSRs. Their exception entry and the vector table's reserved
and unassigned lines all lead to `entry`.

### `finish`

| Step | Why |
| --- | --- |
| Mask interrupts, vector to `last_resort` | nothing else may run |
| Wait until both outputs are empty, at most 50 ms each in total | the text would be lost with the reset |
| `.halt`: spin in RAM | for a debugger, and for a board where a restart is worse |
| `.restart`: request a system reset, then spin in RAM | the watchdog, armed before the report, covers a request that has no effect |

The reset is the chip's system reset by one register write: `LP_AON_HPSYS_SW_RESET` on C6 and H2,
`RTC_CNTL_SW_SYS_RST` on C3, `LP_SYSTEM_REG_SYS_SW_RST` on P4 and S31. It is what
`esp_rom_software_reset_system` does, without a ROM symbol. A system reset also resets the radio, so
`finish` needs none of the module resets of `hal.system.restart`, which resets only the CPU. It
leaves the low-power domain alone, as ESP-IDF's restart after a panic does, so data kept in
low-power memory survives a fault. So does a stray value in a low-power register.

The watchdog's action is `hal.wdt.RtcAction.reset_system`, which ESP-IDF calls `RESET_RTC` and uses
for its own panic. It resets the low-power domain too, so it does not depend on the state that a
fault left there.

`last_resort` needs no stack and prints nothing. It first points the trap vector at `stopped`. With
`.halt` it then spins. With `.restart` it arms the watchdog, armed or not, writes the reset request
and spins. It runs at most once, so it extends the watchdog's time at most once. It writes constants
to registers only. Its watchdog time is one second for the fastest slow clock and the smallest eFuse
multiplier, and up to about half a minute for the others, because it does not read which applies. A
chip on which arming the watchdog itself traps stays in `stopped`.

The watchdog's time in every other place is five seconds of the nominal slow clock, scaled as in
`port/espressif/esp/src/hal/system/restart_c6.zig:arm_backstop`. The output waits add up to at most
2.1 seconds: one second per output for the report and 50 ms per output in `finish`. One second is
about 11 kB at 115200 baud, more than a report. Arming writes registers only and runs from RAM. The
next boot disables the watchdog like any other start.

A restart that comes up into the same fault restarts again. The USB Serial/JTAG loader stays
reachable, because it does not depend on the image.

### Core 1

On S31 a fault on core 1 records its cause for core 0 and parks, as `multicore_s31.zig:secondary_fault`
already does. That path neither panics nor logs, so it cannot nest. Core 0 decides what follows.

### Benches

When `esp_coex_expected_fatal` names a non-null step, the radio fail-stop repeats its verdict
with a fresh output budget each time. A null or absent step gives one report and `finish`.
The repeating benches select `.halt`. A companion bench also requires `.halt` because it must
avoid a chip reset. Selecting `.restart` there fails compilation.

## Prior art

- ESP-IDF v6.1.1 `components/esp_system/panic.c:esp_panic_handler`: prints the cause, registers and
  stack, then restarts by default (`CONFIG_ESP_SYSTEM_PANIC_PRINT_REBOOT`). It counts entries per
  core to notice a second panic; here the vector does that, so a corrupt counter or stack cannot
  defeat it. Halting is a choice there too.
- ESP-IDF v6.1.1 `components/esp_system/port/panic_handler.c`: arms the RTC watchdog before it
  prints. It feeds the watchdog between parts of the report; here nothing feeds it.
- [Radio fail-stop](esp-radio.md#radio-fail-stop): RAM-resident polled output. Its console moves into
  the shared code, and the fail-stop now restarts.
- `port/espressif/esp/src/hal/system/restart_c6.zig`: the watchdog backstop and its clock scaling.
  It runs partly from flash, which a fault cannot rely on.
- [Cortex-M stack protection](cortex-m-stack-protection.md): a fault handler that must not trust the
  stack.

## Shared patterns

- [ESP RAM placement check](esp-ram-placement.md): proves that the path needs no flash.
- [ESP CLIC trap path](esp-clic.md): trap entry of P4 and S31.
- [USB Serial/JTAG logger](usb_serial_jtag_logger.md): `prepare_panic` takes the logger over before
  the panic text.
