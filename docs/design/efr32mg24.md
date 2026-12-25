# EFR32MG24 port and the XIAO MG24

Covers: port/silabs/efr32/, examples/silabs/efr32/

Status: phases 1 to 4 are implemented and pass their self-tests on a board. Later phases describe the intended design.

Sources: "DS" is the EFR32MG24 data sheet Rev 1.2, "RM" the EFR32xG24 reference manual Rev 1.1, "ER"
the EFR32MG24 errata Rev 0.9, "SCH" Seeed's XIAO MG24 schematic v1.1, and "SDK" Silicon Labs'
Simplicity SDK 2026.12.0, with paths relative to `platform_core/platform/`.

## Purpose

A port for Silicon Labs' EFR32MG24, a Cortex-M33 with a 2.4 GHz radio. The first chip is the
EFR32MG24B220F1536IM48-B (1536 kB flash, 256 kB RAM, 78 MHz) and the first board is the Seeed Studio
XIAO MG24. Every image shares one startup sequence: bus security, power, clocks, then a
microsecond time base. A comptime option changes any of these choices; no driver sets up a
clock of its own.

This doc covers the chip and board definition, register definitions, startup, clocks, time, flashing
and recovery, and the plan for everything after. The radio has its own doc,
[efr32-radio.md](efr32-radio.md). DMA, low power and the Secure Engine get their own tables, reviewed
before their code, as [`DRIVER_DESIGN.md`](../../DRIVER_DESIGN.md) requires.

## Phases of the work

Each phase ends with a self-test image on a board. The radio library is the largest unknown, so it
is tried right after the first boot, before any peripheral work depends on it.

| Phase | Contents | Ends when a board shows |
| --- | --- | --- |
| 1. Boot | chip, board, register definitions, startup, clocks, time base, GPIO, UART | the LED blinks, the serial port reports the reset cause and the measured clocks, time agrees with the 32 kHz crystal, and the self-test confirms [what a reset leaves alone](#what-a-reset-leaves-alone) |
| 2. Radio trial | RAIL linked into an image, no driver yet | IEEE 802.15.4 frames exchanged with another chip in both directions, with hardware ACKs, on both antennas |
| 3. [Peripherals](efr32mg24-peripherals.md) | LDMA, EUSART and USART (UART, SPI), I2C, TIMER and PWM, IADC, watchdog, flash and the [key-value store](kv-store.md) | each driver's self-test, and stored values that survive a power cut |
| 4. [Crypto](efr32mg24-crypto.md) | Secure Engine (random numbers, SHA-256, P-256) and RADIOAES (AES blocks) | published test vectors, and P-256 through the shared crypto providers |
| 5. IEEE 802.15.4 | the driver behind `IEEE802154_Radio`, enhanced MAC included | the shared radio self-tests, then Thread and the radio co-processor examples |
| 6. Low power | EM1P, EM2, EM3 and EM4, wake sources, voltage scaling | timed wake, pin wake, retained memory, and a debugger that still attaches |
| 7. Bluetooth LE | the vendor link layer under the shared [Bluetooth host](ble-host.md), then both radios at once | the host's examples; Thread and Bluetooth together |
| 8. Board extras | the on-board flash and battery voltage | each part's self-test |

Zigbee follows phase 5 when the [stack choice](zigbee.md) covers chips other than Espressif's: the
stack in use today ships only as Espressif libraries.

## Code map

- `port/silabs/efr32/build.zig`: chip and board targets, and the opt-in radio build options.
- `port/silabs/efr32/tools/headers_to_svd.zig`: makes the register definition from the SDK headers.
- `port/silabs/efr32/src/chips/EFR32MG24B220F1536IM48.svd`: its output. Corrections go in
  `port/silabs/efr32/patches/`.
- `port/silabs/efr32/src/hal.zig:init`: the startup sequence. `HAL_Options`: its options.
- `port/silabs/efr32/src/hal/security.zig`, `hal/power.zig`, `hal/clocks.zig`, `hal/time.zig`:
  the steps, in that order.
- `port/silabs/efr32/src/hal/clocks/plan.zig`: clock rates, dividers and wait states as pure functions
  with host tests.
- `port/silabs/efr32/src/boards/seeed_xiao_mg24.zig`: pins, crystal tuning, supply wiring, antenna.

## Decisions

| Topic | Pick and reason |
| --- | --- |
| Register definitions | An SVD generated from the SDK's device headers (`Device/SiliconLabs/EFR32MG24/Include/`), committed with their Zlib notice and marked as generated. The vendor's own SVD comes only in a CMSIS pack under a licence that forbids publishing it, and the public SVD collections hold an older revision of a smaller part. The converter stays in the port so that a newer SDK is one command. |
| Peripheral addresses | Non-secure aliases for everything except SMU and SEMAILBOX, set up at startup with the scheme of the vendor's `SystemInit` (`Device/SiliconLabs/EFR32MG24/Source/system_efr32mg24.c`). The vendor's radio library uses these addresses, and Zephyr does the same. Code itself runs in Secure state. |
| Atomic register updates | CMU, GPIO, PRS and most other peripherals have SET, CLR and TGL aliases of each register at +0x1000, +0x2000 and +0x3000 (RM 4.2.4.3); SEMAILBOX, BURAM and DEVINFO have none. Shared words are changed only through the aliases, so they need no critical section. |
| Start without a reset | Startup turns it into a real reset. A debugger can jump to an image while clocks, timers and oscillators of the previous one run, and many of their registers fault or ignore writes in that state. One reset replaces a stop sequence for every block that a soft reset covers; [the rest](#what-a-reset-leaves-alone) is handled one by one. An earlier image that never cleared the reset cause hides such a start, so the port README asks for a press of the reset button after a debugger replaces other firmware without resetting the chip. |
| Float ABI | `eabihf`, as the vendor's libraries are built. |
| DC-DC converter | Never enabled on this board: SCH leaves VREGSW open and ties DVDD to the 3.3 V supply, so there is no inductor to switch. It stays in bypass, its reset state. The board declares external DVDD. Phase 1 rejects an inductor-equipped board at compile time. |
| Clock source | HFXO, 39 MHz crystal, multiplied by the DPLL to 78 MHz. |
| Time base | TIMER1, one of the two 32-bit timers. TIMER0, the other one, is left for applications. SysTick stops in sleep and counts CPU cycles; SYSRTC ticks at 32 kHz, too slow for microseconds. |
| Flash writes | From RAM. Each 64-bit double-word admits at most two programs per erase; the [KV backend](efr32mg24-peripherals.md#msc-and-kv-region) uses its lower 32-bit half (RM §6.3.12). |

## Board

| Function | Pins (SCH) |
| --- | --- |
| D0 to D7 | PC0 to PC7. D4 is SDA and D5 is SCL; D6 is TX and D7 is RX |
| D8 to D10 | PA3 SCK, PA4 MISO, PA5 MOSI |
| D11, D12 | PA9, PA8: the serial port of the USB chip. PA8 is the transmit pin of the EFR32MG24 |
| D13 to D18 | PB2, PB3, PB0, PB1, PA0, PD2 |
| User LED | PA7, lit when low |
| Debug | PA1 SWCLK, PA2 SWDIO, wired to the USB chip |
| On-board flash | PA6 CS, PB1 data out, PB0 data in, PA0 clock: shared with D15 to D17 |
| Antenna switch | PB5 powers it. PB4 low selects the on-board antenna, high the U.FL connector |
| Battery | PD3 enables the divider, PD4 reads half the voltage |
| Crystals | 39 MHz (10 pF) and 32.768 kHz (12.5 pF) |

This is the plain XIAO MG24; the motion sensor and microphone of the Sense version are not covered.
The board has a reset button and no user button. Its I2C pins follow SCH; Zephyr's board file has the
two swapped. The HFXO tuning, 95, is Zephyr's. It applies to the XI side; the XO side gets 40 more, clamped to
its field, to offset an imbalance inside the chip (SDK `emlib/src/em_cmu.c`, `ctuneDelta`). LFXO runs with
`GAIN` 2, the setting for a 12.5 pF crystal (DS Table 4.26). The same table asks for external capacitors above
12 pF and SCH has none, so the on-chip ones carry the whole load. That is outside what the table specifies, so
start-up time and accuracy rest on measurements of the board. `CAPTUNE` 74 gives 12.4 pF. Zephyr's 44 gives
8.5 pF, and the crystal then runs about 100 ppm fast.
[`rail_measure`](efr32-radio.md#link-measurements) checks both trims, HFXO against another radio.

## Flashing, debugging and recovery

The USB chip on the board is a SAMD11 that offers a CMSIS-DAP probe and a serial port, so no extra
hardware is needed. probe-rs, OpenOCD (its development version) and pyOCD (with the vendor's pack)
know the chip. The chip has no USB of its own and no UF2 bootloader.

No HAL function sleeps below EM1 in phase 1. Press Reset and attach with the board's CMSIS-DAP
probe. To replace a bad image, erase and flash it using the commands in the
[port README](../../port/silabs/efr32/README.md). Always reset after `probe-rs download`
because resuming the flash loader can hit its breakpoint. With the factory firmware of the
on-board probe, probe-rs 0.32 cannot drive the reset line. If the running firmware immediately
enters deep sleep, try holding the board's Reset button, starting the erase command, then
releasing Reset. This procedure still needs board verification.

The debug port is unreachable in EM2 and below unless `EMU_CTRL.EM2DBGEN` is set. Phase 6's
low-power driver will provide a one-second window before entering sleep below EM1 after a
power-on or pin reset. A wake from EM4 is exempt, and `HAL_Options` will let the image disable
the window.

Update the Secure Engine firmware only through the debug port. On parts with a date code before 2216 and
Secure Engine firmware before 2.1.8, an update staged in flash by a bootloader past the 512 kB boundary
disables the chip for good; the debug port is not affected (ER SE_E301).

## Invariants

- **One startup path.** `hal.init` runs before `main`. A root `init` that replaces it calls it first; only the
  reset check of the self-test reads registers ahead of it.
- **Security first.** Before the SMU step, startup touches only EMU's reset cause, lock and reset control, CMU's gate for the SMU and the SMU itself. An access through
  the wrong alias is not a fault the CPU sees: a write is dropped, a read gives 0, and only an SMU flag tells
  (RM 10.3.3).
- **Gate before register.** An access to a block whose bus clock is closed is a bus fault (RM 4.2.1.2), and
  almost all gates are closed after reset.
- **Rates are comptime.** `clocks.rates` comes from the selected `Config`. No driver measures or stores
  a clock rate. A clock that does not start panics; startup never goes on at another rate.
- **Selection order.** `microzig_options.hal`, then the board, then the chip default.
- **Safe order of a clock change.** Flash wait states and bus dividers for the faster rate are in place before
  the CPU switches to it. The CPU runs from FSRCO while the DPLL locks, since the DPLL can
  overshoot (RM 9.4).
- **Limits.** PCLK and the radio's RHCLK never exceed 40 MHz. Startup establishes VSCALE2 before switching away
  from the reset clock and never lowers it (DS Table 4.2, RM 12.3.5.1). Lowering to VSCALE1 checks
  the live SYSCLK and EM01 group A and C muxes and the flash wait states. FSRCO is checked at its
  maximum of 21.2 MHz and HFXO at the board's crystal rate. Other mux sources are rejected. The
  phase 6 power driver restores VSCALE2 before rerunning steps 6 to 9.
- **Every wait in startup is bounded** by an iteration count, and panics when it runs out.
  A ready event observed at the deadline succeeds. USART checks the deadline before starting each
  byte in a multi-byte operation.
- **No reset is trusted to clear everything.** For each block that a soft reset or an EM4 wake leaves alone, startup sets it,
  resets it, or leaves it for a stated reason, whatever the reset cause says ([list](#what-a-reset-leaves-alone)).
- **The FPU is always on**, or EM1 draws extra current (ER CUR_E302).
- **TIMER1 belongs to `time`** unless the image selects `time_base = .none`. Its interrupt is not held off for
  more than 35 minutes.
- **Bus clock gates are owned.** Startup owns the gates it opens in step 4 and never closes them;
  `clocks.disable` does not compile for one of them. With `time_base = .none`, TIMER1's gate is a driver's. A driver opens
  its own gate in `CMU_CLKEN0/1` through the SET alias and closes it when it stops. Gates that several drivers
  need (GPIO, PRS, LDMA) stay open once opened. Startup owns both LFXO and LFRCO bus gates for every
  low-frequency selection, including `.none`.

## Design tables

### Startup sequence

| Step | Action | Reason |
| --- | --- | --- |
| 1 | Mask interrupts, stop SysTick, clear NVIC enables and pending bits, set `VTOR`, turn on the FPU | ER CUR_E302 |
| 2 | Read `EMU_RSTCAUSE` through EMU's Secure and Non-secure aliases and combine the two. If it is zero, unlock EMU through both aliases and set `EMU_RSTCTRL.SYSRMODE` through both aliases. Request a system reset, then panic if it misses its software deadline | A reset always sets a cause bit, and step 5 clears them, so zero means that the image started without a reset. The retained reset control can block SYSRESETREQ (RM §12.5.15). Once enabled the requested reset sets a cause bit (RM Table 12.9). One alias reads 0 (RM 10.3.3), whichever state the SMU is in |
| 3 | Open the SMU clock with one write through CMU's Secure alias and one through its Non-secure alias. Clear `SMU_PPUSATD0` and `SMU_PPUSATD1` except for SMU and SEMAILBOX. Set `SAU_CTRL.ALLNS`, then DSB and ISB. Clear the SMU flags, then the pending bit in the NVIC, then turn on the SMU fault interrupt | RM 10.3; SDK `SystemInit`. By RM Table 10.2 only the Secure write lands after a reset, but the vendor writes through the other alias; doing both is right in either case |
| 4 | Open the gates of the blocks startup uses: SYSCFG, MSC, FSRCO, HFRCO0, HFXO0, DPLL0, LFXO, LFRCO, SYSRTC0, GPIO, and TIMER1 if it is the time base. Unlock EMU. If `EMU_STATUS.VSCALE` is not VSCALE2, clear `VSCALEDONE`, request VSCALE2 and wait for `VSCALEDONE` in a bounded register-only loop. Then move SYSCLK to FSRCO | The 19 MHz reset clock is safe at either voltage (DS Table 4.2, RM 9.3.3). SRAM is inaccessible during scaling. The busy bit may rise late, so wait for the completion flag (RM 12.3.5.1, SDK `emlib/src/em_emu.c:EMU_VScaleEM01`). HFRCODPLL must not feed the CPU while the DPLL locks (RM 8.3.1.1, 9.4.3.1) |
| 5 | Store and clear the reset cause; write `EMU_CTRL` as a whole, with `EM2DBGEN` from the options; write `EMU_RSTCTRL` with its reset value; leave the DC-DC untouched | [Board](#board). `EMU_RSTCTRL` decides which events reset the chip (RM 12.5.15), so a watchdog that no longer resets would otherwise stay that way |
| 6 | Release and disable HFXO and wait until it is off, set the crystal tuning, start it, wait until ready | Its configuration is locked while it runs (RM 9.2.3.7). Tuning comes from the chip's device information, then from the user data token at 0x0FE00100, then from the board (SDK `service/clock_manager/src/sl_clock_manager_init_hal_s2.c`). XI and XO differ, see [Board](#board) |
| 7 | Set flash wait states and the PCLK and RHCLK dividers for the new rate at VSCALE2 | DS Table 4.2: zero wait states through 40 MHz and one above 40 MHz through 78 MHz. FSRCO reaches 21.2 MHz (DS Table 4.28) |
| 8 | Disable the DPLL and wait for `DPLL_EN.DISABLING` and `DPLL_STATUS.ENS` to clear. Set the HFRCO band and the factory tuning, select HFXO as the DPLL reference, set up the DPLL (N, M, phase lock, falling edge, automatic recovery), wait for lock | RM 9.4; SDK `emlib/src/em_cmu.c:CMU_DPLLLock`. Its configuration cannot change while it is enabled, and after a wake it may be |
| 9 | Select the EM01 peripheral clocks, then SYSCLK | One change, after everything it feeds is ready. USART0 uses PCLK (RM Figure 8.2 and §20.3.2.3) |
| 10 | If `SYSRTC_EN` shows SYSRTC enabled or still disabling, unlock it, reset it with `SYSRTC_SWRST` and wait for `RESETTING` to clear, before its clock changes. Unlock the selected oscillator. If the selected low-frequency oscillator already runs with the wanted settings, `CTRL` included, leave it alone. Otherwise release and disable it, wait until it is off, configure it and start it without waiting for it. Select it for SYSRTC, the watchdogs and the EM23 and EM4 groups. Release the low-frequency oscillator that is not selected, both with `.none` | Both can be running, see [What a reset leaves alone](#what-a-reset-leaves-alone). After a reset SYSRTC's clock is LFRCO, on demand, so the bound on `RESETTING` covers LFRCO's start and several of its cycles; a SYSRTC that is off may get no clock at all, and needs no reset. LFXO's configuration faults unless it is off (RM 9.5.3.7), and so does SYSRTC's (RM 4.2.4.4). An oscillator that keeps running also keeps BURTC's time. It starts slowly, and only sleep and the watchdogs need it. Their drivers wait for it |
| 11 | Start the time base. Set the radio interrupt priorities in radio images. Panic if the SMU recorded a fault since step 3. Enable interrupts | Interrupts were masked until here |

### What a reset leaves alone

By the reference manual, a soft reset (software, watchdog or lockup) and a wake from EM4 each reset only part of
the chip (RM 12.3.11, Figure 12.6). CMU, SMU, HFXO, HFRCO, DPLL, TIMER and the other EM0 to EM2 peripherals always start
from their reset values. The EM4 column is for a wake by an interrupt, such as EM4WU or BURTC. The reset pin
and a power-on reset also end EM4, but they are hard resets. These do not always start from reset values:

| State | Kept by a soft reset | Kept by an EM4 wake | Startup |
| --- | --- | --- | --- |
| `EMU_CTRL`, with `EM2DBGEN` | yes | yes | step 5 writes the whole register |
| `EMU_RSTCTRL` | yes | yes | step 5 writes it |
| EMU's sleep and brown-out settings | yes | yes | untouched: a brown-out detector that is on stays on, and the power driver writes in full each register it uses |
| Register locks of EMU, LFXO, LFRCO, SYSRTC, BURTC and DCDC | with their block | with their block | whoever writes a block unlocks it first: steps 4 and 10, the BURTC and power drivers, and the RAIL platform timeout hook |
| Core voltage level | yes | yes | step 4 raises it to VSCALE2 when necessary |
| DC-DC converter | yes | no, EM4 needs it off first (RM 12.3.8.4) | untouched in phase 1 |
| Pin states latched for EM4 | yes, if not yet released | yes, if the image selected `SWUNLATCH` in `EMU_EM4CTRL.EM4IORETMODE` | untouched: the power driver releases them with `EMU_CMD.EM4UNLATCH` once the image has set up its pins. `EMU_STATUS.EM4IORET` tells it that they are latched; the reset cause does not |
| LFXO, LFRCO | yes | yes | step 10 |
| SYSRTC | yes | no | step 10 resets it if it is enabled or still disabling |
| BURTC, BURAM | yes | yes | untouched: an image uses them to keep something across a reset. The BURTC driver stops the block before it configures it |
| Debug interface | yes | no | untouched |

The figure names EMU, LFXO, BURAM, BURTC and SYSRTC. LFRCO and the DC-DC converter are taken
to behave like the rest of their group. Startup does not rely on any
of it: each step works whether the block retains its state or resets. That matters on the XIAO MG24, where
the self-test finds less kept than the table says: after the software reset it requests, of the state it
samples only a word in BURAM is still there. `EMU_RSTCAUSE` then reports `SETAMPER`, a reset by the Secure Engine, beside
`SYSREQ` (RM 12.5.16).

The phase 1 self-test runs at 78 MHz. On a fresh start it starts the oscillator and
SYSRTC and announces one software reset. It writes a test word and an attempt marker in BURAM
and checks the marker while the UART still runs on its configured clock. BURAM is retained
through SYSRESETREQ (RM §17.4.1). It then moves SYSCLK and both EM01 groups to FSRCO, sets one
flash wait state, and lowers the core voltage. Before requesting the reset it writes a
checksummed record in a NOLOAD SRAM section outside the stack and startup zeroing.

With SYSREQ set, the self-test reads back its record and attempt marker in its root `init`
before `hal.init`, opening the gates and reading both aliases as needed. A valid record leads
to a retention report. An attempt marker without a valid record leads to a `reset_retention`
failure without another reset. Without a valid record the retention observations, including
the BURAM test word, are untested. The test consumes its markers so a later reset can start a
new trial.

The test closes the EMU lock and records only deliberate, distinguishable settings of the
voltage, EMU control and reset control, SYSRTC and LFXO running state, the lock, and the BURAM
word. Loss of individual retained values is informational. After startup, the self-test
captures the restored registers before turning LFXO off to measure a fresh start and using it
for SYSRTC. It prints each recovery comparison and checks the documented fields (RM §1.2,
§8.5.12, §9.5.5.2, §12.5.11, §12.5.13, §12.5.15 and §15.5.2). It re-enables the cycle counter
for its own measurements and checks that it advances. If the debugger stopped the counter
during startup, the HFXO and DPLL times are untested. The self-test repeats the captured
results every five seconds. It reports panics on USART0 and configures the UART for FSRCO if
the UART has yet to be set up or the clock has switched to FSRCO for the reset. A panic
repeats the final FAIL line and a double blink every five seconds.

### Clock choices

| `clocks.Config` | CPU | PCLK, RHCLK | Use |
| --- | --- | --- | --- |
| `.hfxo_dpll_78mhz` | 78 MHz | 39 MHz | default |
| `.hfxo_39mhz` | 39 MHz, no DPLL | 39 MHz | lower clock rate; phase 6 may select VSCALE1 with one flash wait state |
| `.fsrco_20mhz` | 20 MHz, no crystal | 20 MHz | bring-up and boards without a crystal; the radio does not work |
| `.custom` | sources and dividers | checked at comptime | anything else, held to the same limits |

The DPLL gives `f = f_ref × (N + 1) / (M + 1)` (RM 9.4.3), with N 3839 and M 1919 for 78 MHz. The low-frequency
source is a second option: `.lfxo` (the board's default), `.lfrco` or `.none`.
DPLL requires N above 300 and a supported HFRCO calibration band (RM §9.4.5.4, RM Table 9.1,
DS Table 4.27). USART0 includes the source tolerance in its 2% baud error budget.

### Time base

TIMER1 counts nominal microseconds from the EM01 group A clock, through its prescaler, over all 32 bits. The
FSRCO option runs from 17.2 to 21.2 MHz (DS Table 4.28), so one nominal microsecond takes
0.943 to 1.163 µs. `sleep_us` waits for enough ticks to cover the requested time at the
fastest rate. The compare channel 0 interrupt at 2^31 and the overflow interrupt each add one to `half_periods`, so
the lowest bit of `half_periods` always equals the top bit of the counter once the handler has run:

    now = half_periods × 2^31 + (counter XOR (bit 0 of half_periods) × 2^31)

A reader loads `half_periods`, then the counter. If the handler has not run yet, the XOR leaves the
top bit set and the sum is still right, so a reader needs no critical section and works at any
priority below NMI. A SysTick base such as the [CH32V time base](ch32v-startup.md) needs a critical section because
one of its periods is too short for this. Each self-test trial explicitly presets its own boundary
and verifies the raw counter crossing, its TIMER1 interrupt, and a single epoch advance.

The DPLL stops by itself in EM2 and below (RM 9.4.3.1). The power driver therefore moves SYSCLK to FSRCO and
disconnects the DPLL's reference before it sleeps. After waking it restores VSCALE2 before running
steps 6 to 9 of startup again.
Then it adds the time that SYSRTC counted: with interrupts masked it writes the counter and
`half_periods` together and clears the two flags. Time never goes back.

### Phases

| Phase | Entered by | Truth holds in |
| --- | --- | --- |
| Reset | reset; step 2 turns a start without one into a reset when it can tell | hardware |
| Clocking | `hal.init` | `CMU_SYSCLKCTRL`, `HFXO_STATUS`, `DPLL_IF` |
| Ready | `time.init` returns | `time.running`, a word in RAM, so that asking never touches a gated block |
| Asleep (EM2 and below) | the power driver | SYSRTC; TIMER1 stands still |
| Failed | a bounded wait expires | panic on the reset clock if voltage scaling fails before the FSRCO switch, otherwise on FSRCO |

### Ownership

| State | Writer | Reader | Rule |
| --- | --- | --- | --- |
| SMU, SAU | startup | hardware | never written again |
| SYSCLK, HFXO, DPLL, dividers, wait states | `clocks` in startup; the power driver around EM2 | hardware | interrupts masked |
| `CMU_CLKEN0/1` | startup for its own gates; drivers for theirs | drivers | SET and CLR aliases only |
| TIMER1, `half_periods` | its handler; the power driver with interrupts masked | any context | `half_periods` is one word, read before the counter |
| `time.running` | `time.init`, last; the power driver clears it before a sleep that stops TIMER1 and sets it after time is restored, with interrupts masked | any context | false whenever TIMER1 stands still, so also after a wake that fails |
| SYSRTC group 0 | the power driver | `time` after wake | group 1 belongs to the radio sequencer (RM 15.3) |

### Events × phases

| Event | Clocking | Ready | Asleep |
| --- | --- | --- | --- |
| TIMER1 compare or overflow | cannot happen, it is stopped | the handler adds one | cannot happen; an event pending at entry keeps the chip awake |
| Interrupt held off across an event | n/a | time stays right for one more half period | n/a |
| Crystal or DPLL not ready in time | to Failed | n/a | on wake: to Failed |
| DPLL loses lock | to Failed | recovers by itself; `DPLL_IF` records it | DPLL is off |
| SMU fault | panic with the peripheral's number | the same | cannot happen |

### Entry points × phases

| Entry point | Reset, Clocking, Failed | Ready | From an ISR |
| --- | --- | --- | --- |
| `hal.init` | once, from Reset | not allowed | no |
| `time.get_time_since_boot` | returns 0, from `time.running` alone | yes | yes, except NMI |
| `time.sleep_us`, `sleep_ms` | panics, since time stands still | yes | yes |
| `clocks.enable`, `disable` | no | yes | yes |
| `gpio` | after step 4 | yes | yes |
| `power.sleep` | no | yes | no |

### Timing budget

| Quantity | Value | Source |
| --- | --- | --- |
| CPU clock limit | 78 MHz with one wait state, 40 MHz with none, at VSCALE2 | DS Table 4.2 |
| PCLK, RHCLK limit | 40 MHz | DS Table 4.2 |
| Flash page | 8 kB; up to 14 ms to erase at 25 °C | RM 6.2; DS flash table |
| Flash word | up to 45 µs to write at 25 °C | DS flash table |
| Voltage scaling | SRAM is blocked for about 32 µs up, 172 µs down | DS Table 4.12 |
| HFXO startup | 16 × 188 µs typical amplitude buildup, plus steady-state settling and each bias-code settling interval | DS Table 4.25, RM §9.2.5.2 |
| LFXO qualification and startup | 1.832 s software limit from the 32768-cycle qualification and 16 × 52 ms typical startup | RM §9.5.5.3, DS Table 4.26 |
| DPLL lock | 50 ms, reported with the measured lock time by the self-test | Software limit. RM §9.4.3 gives no maximum |
| System reset request | 1 ms | Software limit. RM §12.3.11 gives no maximum |
| Half period of the time base | 2^31 µs | [Time base](#time-base) |

An erase aborts by default when an interrupt arrives, and code in flash stalls while flash is
written (RM 6.3.12). The flash driver turns the abort off and reports the stall in its contract; an image
with the radio on needs that number.

## Prior art

- **Silicon Labs SDK** (Zlib parts only): the source for the security step, crystal tuning order, DPLL
  sequence and errata workarounds. Its clock manager, sleep timer and power manager are services with their
  own state; here `clocks`, `time` and the power driver do those jobs, at comptime where they can.
- **Zephyr** `boards/seeed/xiao_mg24`, `dts/arm/silabs/xg24`: the same security scheme, DPLL
  factors and antenna defaults. Its sleep timer driver counts SYSRTC, with 30 µs ticks.
- [ESP32-S31](esp32-s31.md): startup as one ordered table, comptime
  rates, a panic instead of a fallback clock, bounded waits.
- [CH32V startup](ch32v-startup.md): time-base ownership, and an option to leave the timer to the image.
- `port/nordic/nrf5x`: vendor libraries as opt-in build options of the port; [nRF52 hard
  float](nrf52-fpu.md) for the float ABI.
- [RP2xxx low power](rp2xxx-low-power.md): the shape of the sleep and wake contract for phase 6.

## Shared patterns

- [Interrupts](interrupts.md): vector tables and handler types.
- [Main stack protection](cortex-m-stack-protection.md): the Cortex-M33 stack limit register.
- [Base driver interfaces](base-interfaces.md): what the peripheral drivers implement.
- [Key-value store](kv-store.md): the flash backend contract, bound as
  [packed words](efr32mg24-peripherals.md#packing-and-recovery).

## Open questions

- How long SYSRTC and TIMER1 take to read coherently around EM2, which bounds the error per sleep.
  Phase 6 measures it.
- Whether one definition can cover the EFR32BG24 and MGM240 parts, which share the die.
