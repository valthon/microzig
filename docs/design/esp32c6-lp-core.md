# ESP32-C6 LP core across deep sleep

Covers: port/espressif/esp/README.md, port/espressif/esp/build.zig, port/espressif/esp/ld/esp32_c6/lp_sections.ld, port/espressif/esp/ld/esp32_c6/rom_reset.ld, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal_lp.zig, port/espressif/esp/src/cpus/esp_riscv.zig, port/espressif/esp/src/cpus/esp_lp_riscv.zig, port/espressif/esp/src/hal/system/esp32_c6.zig, port/espressif/esp/src/hal/clocks/esp32_c6.zig, port/espressif/esp/src/hal/wdt/esp32_c6.zig, port/espressif/esp/src/hal/wdt/companion_bench.zig, port/espressif/esp/src/hal/system/restart_c6.zig, port/espressif/esp/src/hal/lp_core.zig, port/espressif/esp/src/hal/lp_companion_lp.zig, port/espressif/esp/src/hal/lp_companion_panic.zig, port/espressif/esp/src/hal/adc/esp32_c6.zig, port/espressif/esp/src/hal/lp_io.zig, port/espressif/esp/src/hal/lp_timer.zig, port/espressif/esp/src/hal/lp_uart.zig, port/espressif/esp/src/hal/lp_i2c.zig, port/espressif/esp/src/hal/sleep_c6.zig, port/espressif/esp/src/hal/clocks/sleep_c6.zig, port/espressif/esp/src/hal/pmu_c6.zig, port/espressif/esp/src/hal/pmu_c6_idf.zig, port/espressif/esp/src/hal/pmu_c6_idf_vectors.zon, examples/espressif/esp/, examples/raspberrypi/rp2xxx/src/esp_peer.zig, examples/raspberrypi/rp2xxx/src/esp_peer/

## Purpose

An opted-in C6 flash application loads an LP companion once and lets it run independently.
LP can wake HP with a result or a fault. HP boots, reads the hardware cause and attaches to
the retained image, on revision v0.1 and later (v0.0 never attaches; see below). HP sleep entry goes straight to the existing PMU transaction.

## Code map

Paths in this table are relative to `port/espressif/esp/`.

| Path and entry point | Responsibility |
| --- | --- |
| `build.zig:chips.esp32_c6_lp`, `ld/esp32_c6/lp_sections.ld`, `src/hal_lp.zig` | Keep the separate LP ELF and raw binary. Compile the same resource descriptor and retained layout into both targets. |
| `src/hal/lp_core.zig:load, start, stop, wake, halt, Mailbox` | Validate launch and attach, add result and fault readers, preserve the two hardware doorbells. |
| `src/hal/lp_companion_abi.zig`, `lp_companion_hp.zig`, `lp_companion_lp.zig`, `lp_companion_rtc.zig` | Normalize the paired descriptor, own HP lifecycle and LP foreground service, and read shared RTC snapshots. |
| `src/cpus/esp_riscv.zig:_start_c`, `src/hal.zig:init_sequence`, `src/hal/system/esp32_c6.zig:init` | Classify retention and capture boot evidence before initialization can touch LP state. |
| `src/cpus/esp_lp_riscv.zig:companion_start_c, companion_trap, companion_irq`, `src/hal/lp_companion_panic.zig` | Capture wake source flags on LP restart, dispatch IRQ 30 and preserve terminal faults. |
| `src/hal/lp_timer.zig:now, arm_after, acknowledge, disable`, `src/hal/lp_io.zig:apply`, `src/hal/lp_uart.zig:apply`, `src/hal/lp_i2c.zig:apply` | Share the RTC counter reader, enforce resource ownership and support selected LP sources. |
| `src/hal/sleep_c6.zig:enter_deep_sleep, wake_cause`, `src/hal/pmu_c6*.zig` | Extend the existing deep power plan and boot cause decoder for the companion. |

## Invariants

- HP reset and LP reset are independent. LP interrupt wait preserves execution context. LP PMU
  sleep normally restarts LP at the vector entry, with persistent application data in the retained
  area. [ESP32-C6 TRM v1.2 §§3.9.2, 5.3.2, 8.1.3][trm]
- Every shared SRAM word has one writer while the image is live. Use aligned volatile u32
  accesses with compiler barriers and `fence iorw, iorw` for publish, acquire and MMIO ordering.
  Initialization precedes launch. LP SRAM is accessed without AMOs. Use direct writes for
  trigger and W1C fields. [TRM §§3.7.1, 3.9.3, 12.10.1][trm] [Errata CPU-206 and CPU-863][errata]
- Hardware wake cause, a result and a fault are independently observable. Doorbells coalesce.
  Foreground owns result delivery on both cores. ISRs capture pending sources and defer work.

## Design tables

### Phases

| HP phase | Action | Entered by | Left by and owner |
| --- | --- | --- | --- |
| Boot | Capture reset and cause, attach or load | Power-on, HP reset or deep wake | HP completes startup or reports initialization error |
| Awake | Run application and drain retained records | Boot or returned sleep request | HP starts deep entry or requests asynchronous stop |
| Entering | Apply existing sleep transaction | HP foreground | PMU accepts, or HP restores state and returns the existing error |
| Deep | HP powered down | PMU acceptance | Enabled wake or reset starts Boot |
| Unknown | Old LP may still run. HP blocks LP writes | Non-cold boot with missing or mismatched identity | Proven LP-domain reset starts Boot |
| Stopping | HP invalidates retained identity and submits stop | Stop on a matched image with the ordinary profile and no active debugger | HP clears the wake mask and resubmits sleep after the LP sleep-request window |
| Stop requested | HP has submitted PMU sleep and closed the wake-mask write window | Stop completes the second wake-mask clear | Proven LP-domain reset starts Boot |
| Preflight failed | Startup refused before LP SRAM and peripheral setup | Invalid image, clock, timing or calibration timeout | Proven LP-domain reset starts Boot |
| Cold setup failed | Startup failed after preflight and before kick | SRAM-mux timeout or a later cold setup failure | Proven LP-domain reset starts Boot |

| LP phase | Action | Entered by | Left by and owner |
| --- | --- | --- | --- |
| Running | Execute or service captured sources | First kick, IRQ return or PMU wake | LP selects interrupt wait or PMU sleep, or takes a fault |
| Interrupt wait | Keep context in WFI | LP with local wake IRQs enabled | IRQ or spurious return resumes foreground and rescans |
| PMU sleep | Stall and gate LP, reset at sleep unless the debug profile selected resume at cold launch | LP sleep request | PMU wake restarts or resumes. HP stop masks wake |
| Faulted | Preserve first fault, mask CPU interrupts and park | LP trap, panic or unhandled IRQ | LP-domain reset starts a new image |

### Ownership and layout

Each companion build declares LP pads, UART, I²C, target 1, LP wake sources and whether LP may
request PMU sleep. Only the explicit kick-only debug profile can retain LP execution
context across PMU sleep with an attached debugger. The same descriptor carries the allowed EXT1 pads. Reject overlap and invalid
pin/source combinations at comptime. Runtime EXT1 and legacy GPIO wake arguments must be subsets
of the declared EXT1 pads. HP GPIO operations outside GPIO0–7 remain available regardless of LP
identity. Check HP HAL paths that can touch LP resources, including mux,
hold, gate, reset and clock changes. A comptime-known pad conflict fails compilation.
Fallible runtime setters return `ResourceOwned` before writes. Existing void GPIO and LP-pad
setters panic with “ESP32-C6 LP resource owned or identity unknown” before writes. This runtime
identity check applies to GPIO0–7 even for a pad outside the new descriptor. Hold the local
interrupt guard from the phase and ownership check through the protected writes. HP startup
uses the descriptor directly. The companion HAL reserves the ETM LP wake task.
Include its normalized bytes in the embedded image CRC. HP sets up all pads, clocks,
peripherals and wake detectors at cold launch. HP alone changes shared pad/clock configuration,
including EXT1 setup and rollback. LP accesses its own data, status, clear and transaction
registers. HP never changes LP configuration on attach. Serialize HP RMW against HP IRQs.

| Configuration word(s) | Sole writer and scope |
| --- | --- |
| `LP_AON.GPIO_MUX`, `GPIO_HOLD0`, `EXT_WAKEUP_CNTL`, `LPBUS`; `LP_IO.GPIO0…7`, `PIN0…7`, output enable | HP. Apply pad mux, hold, direction and detector at cold launch. EXT1 may change only its declared pads. LP output uses data set/clear. |
| `LP_PERI.CLK_EN`, `RESET_EN`, `CPU`; `LP_CLKRST.LPPERI`, `LP_CLK_CONF`, `LP_CLK_EN`, `CLK_TO_HP` | HP. Keep the LP IO gate on for HP access to unclaimed pads even with no declared LP pads. HP alone controls clocks and resets. |
| `LP_PERI.MEM_CTRL`, `LP_UART.INT_ENA` | HP initializes before launch. LP is sole writer while live, toggling only the UART wake gate and match IRQ. Preserve other fields. HP never rearms the detector. |
| `LP_UART.CLK_CONF`, divider, framing and detector pattern; LP I²C timing, filtering, clock and FIFO setup | HP before launch. LP owns UART FIFO/status and I²C command, FIFO, status and transaction strobes. For mixed I²C control words LP preserves the configured fields after launch and HP leaves the word alone. |
| LP APM/TEE, watchdog and PMU clock/power tables, `LP_CPU_PWR0`, `LP_INT_ENA`, `HP_INT_ENA`, HP sleep masks | HP. LP uses only its runtime status and direct acknowledgement writes. |
| `PMU.LP_CPU_PWR1` | HP sets the wake selection at cold launch and issues two sleep requests with a zero wake mask during stop. The LP sleep path uses a bounded read-modify-write before observing stop and writes a zero wake mask thereafter. |

[TRM §§3.9, 7.7, 7.9, 7.16, 8.2.4, 12.10.1–3, 27.7, 29.11][trm]
[IDF `lp_core_ll.h:108–145`][idf-hal]

| Word, range or register | Writer | Rule |
| --- | --- | --- |
| LP SRAM `0000–3700` and stacks `3700–3f00` | HP loader, then LP for private data and stack | Offsets from `0x50000000`, end exclusive. Validate the complete image header and BSS bounds before copying. Vectors at `+0`, reset entry at `+0x80`. LP reset clears private BSS only. Reserve `3700–3a00` for IRQ entry, source classification and fault capture, and `3a00–3f00` for foreground execution. [TRM §§3.3, 5.3.2][trm] |
| `3f00–3f18` existing `Mailbox` | HP for application input, LP for sequence and four payload words | Keep offsets. The HAL defines publication and consumption. Applications define input and payload semantics. |
| `3f18–3f28` header and `consumed` | HP | Magic `0x4c504336`, ABI version, CRC-32/ISO-HDLC of the embedded LP image, and `consumed`, in order. Zero sequence and consumed on load. |
| `3f28–3f40` fault | LP | Commit state, kind, `mepc`, `mcause`, `mtval`, and the unowned aggregate source mask. Header supplies identity and ABI. |
| `3f40–3fd4`, `3fd4–3fe0` | Application single-writer words and HP companion lifecycle | Cold load clears this range. Keep calibrated slow and fast periods and the debug-resume byte. HP sets the adjacent stop-submitted byte and cold load clears it. |
| `3fe0–3ff0`, `3ff0–4000` | Existing HP sleep guards and HP bench journal respectively | The cold loader preserves both ranges. The bench owns the reset attempt at `3ff0`, sleep step at `3ff4`, reset step at `3ff8` and tagged journal at `3ffc`. |
| `LP_TIMER.UPDATE` bits 31:29 | HP sets fixed zeros at cold launch. | Each core writes literal `0x10000000` to strobe with those same zeros. No RMW or live configuration change. [TRM §12.10.3][trm] [IDF `lp_timer_reg.h:75–106`][idf-soc] |
| RTC compare and IRQs | HP target 0, LP target 1 | Cancel and clear only the owned one-shot. Clearing `TAR_EN1` does not cancel a loaded compare: IDF marks the bit write-trigger, although the TRM lists it as R/W. Cancelling target 1 therefore moves it to the end of the counter's range. [IDF `lp_timer_reg.h`][idf-soc] Shared counter snapshot below. [TRM §§12.4.3, 12.10.3][trm] |
| PMU wake and reject, EXT1, software latches | HP owns HP masks and EXT1. Each sender sets its doorbell and each receiver clears it. | LP clears its owned sources. HP clears the exception latch only at cold launch. [TRM §§3.9, 12.10.1–2][trm] |
| LP AON STORE9 | HP initializes while LP is quiescent. LP alone can update after launch. | Bit 0 stays set for ROM deep boot. The companion deep path skips the ordinary STORE9 write. HP light sleep is unavailable with this profile. [IDF `lp_aon_ll.h:75–105`][store9] |

### Cold load and retained boot

Read `LP_CLKRST.RESET_CAUSE` and the header after HP BSS initialization and before HAL writes.
A deep reset (`0x05`) or HP-only reset (including software system reset `0x03` and software CPU reset `0x0c`) with matching magic, ABI and
CRC attaches without a kick or LP register initialization. Retain faulted images for inspection.
A reset classified cold (`0x01`, `0x0f`, `0x10`, `0x12`, excluding ambiguous v0.0
watchdog evidence) is the only load path. On v0.0 an RTC watchdog reset can report any cause
and keeps LP SRAM while resetting the LP CPU, so neither cause nor identity proves the image
survived: v0.0 never attaches, and every boot other than power-on or brown-out is Unknown. Brown-out resets LP hardware and can preserve
internal SRAM when the detector selects system reset. On any other boot with missing or mismatched
identity, enter Unknown and return `LpResetRequired`. Block every HP write to LP SRAM,
pads, peripherals and shared LP configuration, regardless of the new descriptor. Mask PMU
delivery at the HP interrupt matrix only. Unknown has no stop or cleanup path. Power-cycle
to replace the image. A matching deep reset earns wake attribution. Capture raw
diagnostics even if attribution fails. Publish boot evidence once per HP boot, before HAL
initialization. Startup, rollback and vectors use internal hooks.
[TRM §§8.1.3–8.1.4 and Table 8.1-1][trm] [Errata RES-7080][errata]

| Startup path | Decision before attach or cold load |
| --- | --- |
| ROM and `esp_riscv.zig:_start_c` | Use the existing flash image and keep LP SRAM out of all load and BSS ranges. Read PMU cause, STORE9, raw LP interrupt flags and EXT1 status before clearing anything. HP interrupt matrix setup changes delivery only. [TRM §§5.3.3, 9.2, 12.10.1–2][trm] |
| `hal.init_sequence`, cache and clock setup | Keep HP CPU/APB/BBPLL, cache and `IMM_HP_CK_POWER` setup. Skip LP initialization and LP PMU rows that would overwrite the live LP policy. [TRM §§8.2.4, 12.10.1][trm] |
| C6 system and LP clock startup | Keep HP PCR and HP APM. On cold boot after preflight, reset ETM and apply the legacy LP APM, TEE and LP_FAST setup, including the oscillator delays. On attach or unknown boot, preserve those controls so startup cannot change a retained LP configuration or disrupt an ETM wake route. [TRM §§3.8–3.9, 5.3.2, 8.2.4, 11.3, 12.10.1, 19][trm] |
| Watchdog, time, EXT1 release, USB and RTOS | Keep HP MWDT, HP SYSTIMER and HP routing. Keep application RWDT/SWD and USB recovery writes only with known identity or after cold preflight. The bench owns its RWDT from HP image entry, regardless of LP identity. On attach capture status, release held EXT1 pads within the descriptor’s selection, then disable selection. Publish EXT1 selection and fence before taking any hold, and release holds before erasing selection on rollback. A reset mid-setup leaves the selected holds discoverable. On identity mismatch skip cleanup. Cold startup disables EXT1 selection and clears retained holds before pad setup. [TRM §§7.9, 12.10.2, 13][trm] |

On a proven cold boot, preflight before cold LP startup or invalidating any header. Validate
image, descriptor and clock selection. Read wafer revision from eFuse `RD_MAC_SPI_SYS_3` and refuse calibrated LP UART on v0.0 (`UnsupportedClock`). When required, use the bounded TIMG0
RC_FAST measurement from `clocks/sleep_c6.zig:calibrate`, with its v0.1+ divider route and
XTAL reference, under the HP critical section. Use the measured RC_FAST period for checked
UART divider calculation. Measurement uses only temporary TIMG0/PCR and HP-facing
`CLK_TO_HP` calibration routing. Restore those controls on all exits and suppress SRAM
milestones. Timeout or invalid baud returns before writes to LP SRAM, pads, peripheral
gates or detector. [TRM §§8.2.4, 14.3][trm] [IDF `efuse_reg.h:720–729`][idf-soc] [Errata CLK-6996][errata]

After preflight succeeds, invalidate and fence any old magic, then configure the SRAM mux
with a bounded status check. A timeout enters Cold setup failed and `startup_result()` reports
`Timeout`. This phase authorizes no launch, RTC strobe or LP resource write. Set up the descriptor
and STORE9, clear stale latches and load LP.
Issue `HP_TRIGGER_LP`, fence, then publish magic. HP reset before publication enters Unknown.
An HP-only reset after publication attaches, except on v0.0 (see above).

HP `stop()` stays asynchronous with respect to PMU sleep completion. It returns
`DebuggerAttached` for the context-preserving debug profile even with the debugger
detached, or when ASSIST_DEBUG reports an active debugger. This check precedes interrupt
routing, retained identity and PMU writes. A debugger must stay detached throughout stop.
HP unmaps source 13, invalidates and fences magic, then publishes and fences the HP-owned
stop-submitted byte. One HP write clears every LP wake source and strobes `LP_CPU_SLEEP_REQ`.
The request applies to running, WFI, PMU sleep and faulted LP phases. Reuse requires an
LP-domain reset.

LP masks machine interrupts for a fixed sequence. From the `LP_CPU_PWR1` load through
the I/O fence, it executes five instructions (`lw`, `lui`, `or`, `sw`, `fence`).
The sequence has no branch, call, stack access or IRQ delivery. While HP is active the
companion runs LP on RC_FAST. In the companion profile, no other LP bus master competes
with this sequence during the delay. HP finishes and fences its initial writes before
waiting. Budget 16 clocks per instruction for the pipeline and LP bus, and use twice
the retained TIMG0-measured RC_FAST period to allow for clock drift and
calibration rounding. The wait bound is `floor(5 × 16 × 2 × period_q19 / 2^19) + 1`
microseconds. HP passes twice that value to the ROM delay as margin for LP bus timing.
C6 clock configs use whole MHz, so the ROM stores the exact HP ticks per microsecond.
The TRM describes the bus and clocks without specifying a worst-case load, store or fence latency. The concurrent
PMU-request bench case must validate the timing budget by witnessing an old mask
restored before the final write and checking that it stays clear afterward.
[TRM v1.2 chs. 3, 5, §§8.2.4.2, 12.4.2.5, 14.3.6][trm]

After the wait, HP clears the mask and strobes `LP_CPU_SLEEP_REQ` in the same write before
publishing Stop requested. The fresh request puts LP back to sleep if the PMU accepted
a wake while a stale LP write temporarily restored its mask. LP requests observing the
stop-submitted byte strobe with wake masked, so a second LP iteration cannot perpetuate a
stale mask. HP waits for elapsed time alone. This extends IDF v6.1.1, whose stop routine
clears the mask and requests sleep without fencing off a concurrent LP read-modify-write.
Register 12.54 reserves the FORCE_STALL and STALL_RDY fields named by the IDF header.
On silicon the LP core goes quiet after the PMU stop request with wake masked. A
masked doorbell leaves it quiet, and the next enabled doorbell starts the LP clock.
Heartbeat and the ETM clock-start event establish these outcomes even when WAITI is
ready and STALL is clear. [TRM v1.2 §§3.8–3.9.2 and registers 12.54–55][trm]
[ESP-IDF LP core implementation][idf-lp]
[TRM v1.2 §3.9.2, Fig. 3.9-1, §12.10.1 registers 12.54–12.55 and Programming Reserved Register Field][trm]
[IDF `pmu_reg.h:3040–3053`][idf-soc] [IDF `lp_core.c:328–345`][idf-lp]

#### HP clock transitions during sleep

C6 sleep and software o-code calibration enter undivided XTAL by speeding up CPU
before AHB, then selecting XTAL. The HAL marks BBPLL as needing calibration when
software o-code powers it down or when the PMU completes sleep, including sleep
entered on XTAL. An entry that aborts before the request or is rejected by the
PMU preserves the existing calibration state (TRM v1.2 §§12.4.2.2–3).

Restore first runs any pending BBPLL calibration at undivided XTAL, whatever
the saved CPU source: USB Serial/JTAG takes its 48 MHz clock from BBPLL even
while the CPU runs on XTAL (TRM v1.2 §32.2). On XTAL restore, the HAL then
slows AHB before CPU. On PLL restore, it configures the high-speed fields at
undivided XTAL, selects the PLL, then restores its inactive low-speed fields.
A calibration timeout leaves calibration pending for retry. An XTAL caller
gets its clock back and the error; a PLL caller is left with both clocks at
undivided XTAL and the ROM at 40 ticks per microsecond.
`Config.apply` to PLL also brings both clocks to undivided XTAL before any
pending calibration. It panics on timeout with the clocks still at undivided
XTAL. Only successful BBPLL calibration clears the pending state.
Ordinary HP sleep drops USB pads before the PMU request and keeps them off if
BBPLL calibration fails. Software o-code also runs with the pads off during
companion cold startup. The pads stay off only when the BBPLL calibration
fails; either failure is reported through the companion startup result. The
companion bench sleep
entry accepts the default `.refuse` policy and can keep the pads enabled so a
PMU rejection can be reported over the same USB session. Ordinary sleep
accepts `.detach` and `.detach_and_wait_for_host` with enabled pads. After a
drop and with a good PHY clock, it holds for 10 ms before reattaching.
`Diagnostics.usb_bus_reset` records the reset wait outcome on return if a host
was counted. Companion cold start reattaches without host accounting. The HAL
serializes these transitions with interrupts masked.
[C6 TRM v1.2 §8.2.4.1][trm]
[ESP-IDF v6.1.1 rtc_clk.c](https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/port/esp32c6/rtc_clk.c)

## Result, fault and wake

- **HP input.** Write the application word, fence, and write `HP_TRIGGER_LP`. LP clears its
  software flag before acquiring the word. The application defines how to use the latest value,
  including on restart or a coalesced kick. The HAL treats the kick as a hint.
- **LP result.** When `consumed == sequence` and the previous software latch is clear, write
  payload, fence, publish the next sequence, fence, then write `LP_TRIGGER_HP`. Zero denotes
  the initial empty slot. Increment modulo u32, skipping zero. A producer cannot lap the
  consumer because the next publication requires consumption of the current one. A busy slot
  returns `Busy` immediately. The application may accumulate in LP-owned counters or retry on
  a later work cycle. LP does not wait for HP to enter sleep.
- **HP drain.** One HP foreground owner samples the raw software latch, then acquires the
  sequence. With the latch set and a new sequence, copy the payload and fence before writing
  `consumed = sequence`. Clear the latch **after** that write and fence. LP cannot replace the
  slot across this clear because it requires both consumption and a clear latch. After HP reset
  between consumption and clear, equality tells boot to clear without redelivery. After reset
  before consumption the record remains available. A sequence visible before its doorbell
  is left for a later drain. The source-13 handler below owns HP software delivery.
  Ring `HP_TRIGGER_LP` after consume/clear as an optional rescan hint.
  [TRM §§3.9.3, 12.10.1][trm] [IDF `lp_core.c:348–371`][idf-lp]
- **Fault.** Mask CPU interrupts and perform first capture on the emergency stack.
  In the companion vector table, slot 0 handles synchronous faults and slot 30 handles
  the LP interrupt. IRQ entry swaps `sp` with `mscratch` and spills `t0` on the emergency
  stack. The next swap restores the stack top to `mscratch` and retrieves the foreground
  `sp`. The IRQ frame holds that `sp` until return. The dispatcher receives the original
  trap CSRs and runs with global interrupts masked. The synchronous vector reloads the
  emergency stack top into both `sp` and `mscratch` before inspecting the record. Explicit and
  safety panics use stackless Zig ABI adapters that jump to the naked stack switch. The
  record holds the panic handoff PC and zero cause and value. Foreground IRQ polling and
  PMU latch polling switch stacks before reading and classifying sources. Successful polls
  restore the foreground stack. A polled unowned source records its aggregate source mask
  with zero CSR fields. After committing, panic and unowned-source paths
  execute a deliberate illegal instruction to assert hardware trap wake (bit 12), then use
  the same terminal path as a synchronous trap. That path triggers HP and parks. Separate the deliberate exception
  continuation from an unexpected re-entry, which preserves any record and parks without
  restarting optional output. Bit 12 can wake HP before a synchronous record commits. HP
  returns `fault_record_unavailable` with raw evidence if its finite read deadline expires.
  Optional bounded LP UART hex output follows commit and notification. HP can inspect
  a result alongside the fault. An incomplete publication survives until LP-domain reset.
  [TRM §§3.3, 3.5, 12.10.1][trm] [IDF `vector.S:96–124`, `lp_core_panic.c:53–88`][idf-ulp]
- **HP IRQ.** One level handler owns PMU interrupt source 13. Sample enabled pending causes.
  For exception, record foreground work and mask only `LP_CPU_EXC_INT_ENA`, preserving its raw
  latch. Software delivery stays enabled unless software is also pending, in which case mask
  only `SW_INT_ENA` and schedule the drain. Foreground clears software after the copy, then
  unmasks software under its HP critical section. An assertion while masked is delivered on
  enable. Boot attach and rollback snapshot raw under the HP mask before enabling either
  cause, including any pending cause whose enable was already masked. Apply the same
  scheduling logic. Arm software if no drain is queued and exception only if its raw latch
  is clear. A captured exception stays masked until cold launch clears raw. Leave source 13
  routed even while software drains. In Unknown leave the source unmapped at the HP matrix.
  [TRM §12.10.1][trm] [IDF `interrupts.h:17–31`, `pmu_reg.h:2517–2643`][idf-soc]
- **Deep entry.** Let `extra` be bit 1 for configured EXT1 and bit 4 for configured target 0,
  ORed together when both are configured. Set `WAKEUP_ENA = 0x1800 | extra` and
  `SLEEP_REJECT_ENA = 0x0800 | extra` with `SLP_REJECT_EN = 1`. Clear only stale common
  wake/reject status. If the final raw check finds a trap or pending LP software notification,
  return `Rejected` via rollback with the pre-request raw evidence. The software latch can
  already be pending before the PMU is in a state to recognize it as a sleep-reject event.
  Otherwise submit `SLEEP_REQ` without waiting for LP. A trap
  asserted after that check wakes an accepted request via bit 12. Trap alone cannot cause
  hardware rejection. A pending software trigger or other enabled reject source can return
  `Rejected` with its own evidence, including if the fault’s post-commit software trigger
  wins the race. Retain both raw LP latches through rollback. Trap wake is always enabled.
  Use the interrupt-wait profile for target 0 or disjoint EXT1. LP PMU sleep can clear their
  cause before LP could save it. Deep HP UART and LP ETM dependent on HP are unavailable.
  [TRM §12.4.2 and Tables 3.9-1, 12.4-1][trm] [IDF `pmu_bit_defs.h:23–24`,
  `pmu_sleep.c:369–401`][idf-pmu] [IDF `esp_pmu.h:140–160`][idf-reject]
  [IDF `soc_caps.h:557`][idf-soc]
- **STORE9.** LP clears bits 31:1 before publishing each new result. For an outstanding
  result, LP uses interrupt wait unless it observed live cause zero before ringing and live
  bit 11 after ringing. LP tests for it on normal work passes, without polling for HP.
  That observation permits LP PMU sleep with a backup of this wake if the chosen detector allows it.
  Before requesting LP PMU sleep, OR `(live & 0x7fffffff) << 1` from that observation
  into STORE9 and fence. Keep the saved bits through later LP restarts and sleeps until the next
  publication. With no outstanding result, there is no result backup to create. The fault
  path never requests LP PMU sleep. On matching deep boot, OR PMU-before, applicable STORE9
  (`store9 >> 1` with a still-unconsumed result), and PMU-after. Sample before draining
  or modifying HP IRQ routing. With a pending result its sequence and backup remain associated
  until HP consumes it. ESP-IDF saves the PMU cause before LP sleep under
  `SOC_LP_CORE_HW_AUTO_CLRWAKEUPCAUSE`. The tested C6 retained an isolated HP timer
  bit through LP sleep and restart. Keep STORE9 as a defensive backup for
  matched results if live evidence is absent or changes during capture.
  Report bit 31 unknown when absent from live status in the LP PMU-sleep profile. Decode
  EXT1, GPIO, timer, UART0, UART1, LP software and LP trap as bits 1, 2, 4, 6, 7, 11, 12.
  Copy the EXT1 u8 pin status only with bit 1. An application result alone supplies no cause
  bits. [TRM Table 12.4-1 and §12.10.1][trm] [IDF `sleep_modes.c:2540–2563`][idf-sleep]
  [IDF `lp_core_utils.c:157–182`][idf-util] [STORE9 encoding][store9]

### Power, wake sources and debugger

Keep the existing HP deep power-down sequence for CPU, HP AON, TOP, modem, XTAL, BBPLL
and flash supply. Preserve LP AON, low-speed LP SRAM (`LP_SLEEP_LP_MEM_DSLP=0`), LP
peripheral power, the LP IO gate and the gates for declared UART and I²C clients. Keep RC_FAST as LP_FAST
with `FAST_ORI_GATE` forced and preserve calibrated RC_SLOW or a working selected XTAL32K.
Apply IDF's RC_FAST bias overrides: active HP/LP DBIAS from calibration and LP attenuation
zero, with the HP regulator still off in deep. Leave the retention policy in force across
rejection and boot. Keep the existing USB detach, watchdog guard and flash boot.
[TRM §§8.2.4, 12.4.2–3][trm] [IDF `sleep_modes.c:585–605,3055–3067`,
`clk_gate_ll.h:119–129`, `pmu_sleep.c:283–334`, `pmu_param.c:352–366`][idf-pmu]

The HP bench requires an ESP32-C6 flash image-boot layout and the ESP-IDF v6.1.1
second-stage bootloader with `CONFIG_BOOTLOADER_WDT_ENABLE=y` (the default).
The invariant is that a hardware watchdog that resets the chip is armed at every
instant along the flash-boot handoff and throughout the bench run.

- ROM flash boot enables both RWDT and MWDT0 flash-boot protection. On timeout,
  RWDT resets the main system and RTC, and MWDT0 resets the HP core for another
  boot attempt. [TRM v1.2 §15.2.2.4 and Table 8.1-1][trm]
- The stock bootloader clears RWDT flash-boot mode. Its call to `wdt_hal_init()`
  clears `WDT_EN` and disables stage 0. MWDT0 flash-boot protection stays armed
  through this interval. The bootloader then configures stage 0 as `RESET_RTC`
  using `CONFIG_BOOTLOADER_WDT_TIME_MS` (9 s by default), enables RWDT, and only
  then clears MWDT0 flash-boot protection.
  [ESP-IDF v6.1.1 `bootloader_esp32c6.c:167–172`][idf-boot-c6]
  [`bootloader_init.c:76–110`][idf-boot-wdt]
  [`wdt_hal_iram.c:32–40`][idf-boot-wdt-init]
  [`Kconfig.projbuild:281–320`][idf-boot-wdt-config]
- The bootloader jumps to the MicroZig entry with its ordinary RWDT running.
  In `esp_riscv.zig`, `startup_logic._start_c` masks interrupts and calls
  `lp_companion_bench_arm_watchdog` before `initialize_system_memories`.
  `lp_companion_hp.zig` exports that symbol as `companion_bench.start`,
  which feeds and retimes the inherited RWDT. MicroZig keeps `WDT_EN` set and stage 0 set to system reset through that handoff and
  the cold, deep-attach, attach and Unknown startup paths.
  [ESP-IDF v6.1.1 `bootloader_utility.c:1143–1163`][idf-boot-entry]
  [`bootloader_utility.c:1179–1186`][idf-boot-exit]
  [TRM v1.2 §§15.2.2.2, 15.6][trm]

Main checks and refreshes it before USB recovery or fixture work. Long, bounded
console and peer waits feed it as they advance. The verdict refreshes the deadline and feeds
it throughout delivery. Bench build-failure fixtures exercise RWDT disable,
application restart, the application sleep entry, direct access to the private
sleep request, and both ROM reset externs. The HP bench target omits the
application ROM reset symbols, so an extern redeclaration fails at link time.

The bench deep-sleep wrapper requires a nonzero RWDT deadline at compile time and checks
that a requested timer wake comes first. The watchdog stays armed through setup, sleep,
rollback and USB recovery. The bench keeps USB pads enabled through preparation and reset
injection. Actual HP deep sleep can interrupt USB when HP clocks or power stop. The canary shortens its deadline before its START
replay. Other sleep variants use the regular bench deadline. The private
`sleep_c6.request_sleep` refreshes the selected deadline again after the final
bench hook and immediately before the PMU request. A rejected sleep refreshes
the awake deadline after rollback. No RTC timer is armed for recovery. The RWDT counts the
selected RTC_SLOW_CLK, which the retained companion profile keeps running in HP_SLEEP and
LP_SLEEP. Bench entry clears both watchdog sleep-pause controls. Stage 0 uses system reset,
so expiry resets HP, the PMU and RTC peripherals even with every wake source silent.
[TRM v1.2 §§8.1, 8.2.3, 15.2.2, 15.6][trm]

The RWDT system reset is `0x10`, classified cold on v0.1 and later. On v0.0 the reset code is
ambiguous and the classifier returns Unknown. The bench checks
its retained journal and transition evidence before resuming a trial.
The recovery canary masks all PMU wake and reject sources and expects this reset.
On a cold boot, HP stores a new attempt ID and marker in LP SRAM and arms the RWDT
before offering `LP_RECOVERY START id=<id>` on USB. The bounded live replay records
USB timeouts in LP SRAM and proceeds to sleep. HP marks setup after verifying the
PMU masks and signals LP at the PMU request. LP records the sleep-start latch and
XTAL-off state before returning to interrupt wait. Startup captures the retained
record before reloading LP. The watchdog boot replays the same START, any START write
timeout and the verdict. It prints `LP_RECOVERY RECOVERED` when the journal, recorded
setup, request step and LP entry witness establish the expected recovery.

Whenever a retained canary attempt supplied a snapshot, the verdict includes
`LP_RECOVERY lp progress=...`, including when the entry witness is missing.
The low byte records every observed step in bit order:
command, witness loop, sleep-start latch, XTAL off, entered write, LP PMU
sleep request, interrupt wait (WFI), and terminal park. The next byte is the
last step's one-based index. The reset-entry count increments before BSS clear
and survives a restart independently of the count of entries to main.
`LP_RECOVERY trap mepc=...` reports a committed synchronous trap with the
interrupted `ra` and `sp`, low `mcycle`, the progress at the trap, and LP PMU
interrupt and clock state. Compare the last step's cycle to the trap cycle
within the same LP execution. The cold loader clears these bench-private
words on a successful cold load.

TRM v1.2 §8.1.1 guarantees internal-memory retention through system resets, and
Table 8.1-1 identifies reset reason `0x10` as a system reset. Section 5.3.2 covers
LP SRAM retention in deep sleep. ESP-IDF's [RTC watchdog reset test][idf-rwdt]
verifies that RTC no-init data in LP SRAM survives the system reset.
[TRM v1.2 §8.1.1, Table 8.1-1, §§12.4.2.1–3, 15.2.2.1–2, registers 12.24 and 15.1][trm]
[Errata RES-7080][errata]

The cold path performs the analog regulator handoff and applies the initial HP and LP
power rows and force defaults. On power-on it then applies the eFuse o-code override or
runs bounded o-code calibration. Only after this setup succeeds does it install the retained
LP fields of the deep plan and kick LP. A failed snapshot returns `Timeout` through CPU clock
restoration. Startup reports the Cold setup failed phase and leaves launch invalidated.
This follows the default C6 configuration of IDF, where `CONFIG_ESP_ENABLE_PVT` is off and
the regulators use fixed calibration-dependent DBIAS. [IDF `Kconfig:390–398`][idf-sleep]
HP entry
applies the HP deep fields and restores HP initialization on the first request after
HP-only or deep reset. The mixed minimum-sleep
and analog-wait words are updated with the owning fields masked. The calibrated periods used
for these plans are kept in retained SRAM. Entry, re-entry and rollback leave the cold LP
memory, clock, bias and regulator values in place. [TRM §§12.4.2.3–7][trm]
[IDF `pmu_init.c:88–96,122–133,228–231`, `pmu_sleep.c:283–334`][idf-pmu]

IRQ 30 decodes `LPPERI.INTERRUPT_SOURCE` without bit 4 (modem) and samples enabled peripheral status. Clear
`mie[30]` on entry and leave it clear across `mret`. Vector dispatch and foreground polling
classify and capture from the same GPIO, UART, PMU and timer samples. An unowned assertion,
including an enabled timer overflow, enters terminal capture before any sampled latch is
cleared. A latch raised after the sample remains for the next pass, subject to same-source
coalescing. LP PMU restart and debug continuation sample the raw latches once, qualify
wake capture against `LP_CPU_WAKEUP_EN`, and check unowned IRQs using the same samples
qualified by their interrupt enables. Restart capture is entered only from the reset vector.
After writing the PMU sleep strobe, keep retiring instructions during the configured stall
interval, following IDF's running loop after its strobe. If an interrupt prevents a reset-mode PMU stall, the continuation services the enabled
interrupt. Debug continuation checks the raw latches before
restoring global interrupt delivery. After service, `service_complete()` re-enables IRQ 30.
A vector that captures nothing, from a modem assertion, also leaves IRQ 30 masked until the
next `service_complete()` or wait; foreground polling still sees every owned latch.
For WFI, mask global MIE,
enable `mie[30]`, and check the aggregate delivery status in `LPPERI.INTERRUPT_SOURCE`, without
bit 4, so unowned pending sources cannot be overlooked. Execute WFI only if none are pending.
A modem assertion still ends WFI, because all LP sources share IRQ 30. After
WFI or a pending check hit, restore global MIE briefly if it was enabled at entry. This
gives an enabled pending IRQ its vector before foreground polling. Then mask IRQ 30,
reconcile remaining latches and restore the caller's global MIE.
[RISC-V Privileged Architecture v1.13, Machine Interrupt Registers and WFI][riscv]

| LP source | IRQ bit / PMU select bit | Capture, then mask or clear | Foreground service and rearm |
| --- | --- | --- | --- |
| HP kick | 5 / 0 | Read `HP_SW_TRIGGER_INT_RAW`, then W1C `HP_SW_TRIGGER_INT_CLR` | Acquire input and consumption after the clear. New kicks coalesce. |
| LP UART | 2 / 1 | Capture an open-window match, mask match IRQ, close the UART gate, then W1C the UART match | Drain RX while closed. After HP consumption and latch clear, W1C stale status, open the gate, fence and W1C again with the match IRQ masked. Fence before arming the IRQ. The second W1C starts acceptance. A PMU wake with no fresh match falls back to WFI. |
| LP IO | 0 / 2 | Capture selected latch and levels, then W1C only captured pins | Process captured edges before restoring IRQ 30. Same-pin edges before the clear coalesce. The status latch needs `LP_IO.DATE.CLK_EN`, which HP sets at cold launch. [IDF `rtcio_ll_intr_enable`][idf-rtcio] |
| LP timer | 3 / 4 | Capture the sampled compare, disable its interrupt, then W1C only that latch | Preserve a due expiry. Program the new target against a fresh count, then clear the latch, because the old compare stays live until it is replaced. |
| Modem | 4 / none | Not sampled, captured or cleared. The SVD names it `modem_lp_int`, and IDF v6.1.1 gives it no LP handler. Measured with `selftest_lp_ieee802154` and the 802.15.4 radio only: it asserts around each transmission, stays asserted while HP holds off the radio interrupt, and was not seen while the radio was closed. [TRM §3.10 register 3.28][trm] [SVD `LPPERI.INTERRUPT_SOURCE`][svd] [IDF `lp_core_interrupt.c:74–81`][idf-lp-intr] | None. An assertion ends an interrupt wait; the foreground rescans and waits again, so a companion in interrupt wait does not idle while an HP radio event waits for service. A PMU-sleep companion that takes an interrupt wait instead of PMU sleep, such as one whose result is unconsumed before HP's wake cause is retained, rescans the same way. Bit 4 does not block PMU sleep: once HP consumed the echo result, the companion reached PMU sleep with the bit asserted. It is not a PMU wake source, so a sleeping companion stays asleep. |
| Unowned source | 1 for LP I²C, or an undeclared subsource of an owned aggregate bit | IRQ delivery stays masked through terminal fault. It is not selected for PMU wake. | No rearm. |

UART detector builds reserve the normal result slot for matches and declare target 1.
While the match is outstanding, LP uses WFI with a bounded target-1 rescan interval and
HP kick enabled. If HP faults or resets before drain completes, LP keeps the gate closed.
The rescan covers a reset after HP clears its software latch but before it kicks LP. HP
leaves UART and PMU LP detector flags to LP. LP cancels its automatic retry compare before
opening the next UART window, preserving a due expiry. LP clears its UART match and resets its PMU
detector via the gate. After the ordered discard LP leaves new flags for the next capture.
LP I²C uses target 1 and bounded reads, discarding NACK, timeout and partial samples.
Clock validation excludes RC32K and XTAL-dependent LP clients.
[TRM §§3.2–3.3, 3.9 and Table 3.9-1, register 3.28, §§7.16.4, 12.4.3, 27.4.8, 29.4–6][trm]
[IDF `lp_core_utils.c:38–99,207–232`][idf-util] [Errata CLK-8588][errata]

Probe the HP ASSIST_DEBUG active bit before HP deep entry and refuse entry when attached
or when cold launch selected debug resume. Ordinary profiles preserve their wait mode and
wake selection with or without the debugger. PMU profiles use WFI while a target is too
close to its deadline, an outstanding result still lacks a wake backup, or a UART
rescan is required. The explicit kick-only PMU debug profile
suppresses reset-at-sleep on an attached launch and uses HP kick to resume the saved
continuation. With the debugger detached at launch it restarts at `+0x80`. C6 provides no
separate LP module reset.
[TRM §§3.8–3.9 and ch. 18][trm] [IDF `lp_core.c:139–169,328–345`][idf-lp]
[`assist_debug_ll.h:132–135`, `lp_core_ll.h:36–49,78–100`][idf-hal]

### Events × phases

| Event | HP Boot | Awake | Entering | Deep | Unknown | Stopping | Stop requested |
| --- | --- | --- | --- | --- | --- | --- | --- |
| LP software | Snapshot then drain on attach | Schedule and drain | Reject or wake | Bit 11 boots HP | Raw diagnostics only | Preserve evidence | Preserve evidence |
| LP trap | Snapshot then mask exception on attach | Mask exception, retain raw | Raw check rejects. A later trap wakes unless another source rejects | Bit 12 boots HP | Raw diagnostics only | Preserve evidence | Preserve evidence |
| Target 0 or EXT1 | Capture before release on attach | Disarmed | Clear old flags, arm and preserve new flags | Wake in interrupt-wait profile | Preserve retained state | Disarmed | Disarmed |
| PMU rejection | Diagnostics only | No request | Capture before rollback and cleanup | Accepted | No request | No request | No request |
| HP reset | Reclassify | Reclassify | Reclassify | Boot | Reclassify | Non-cold enters Unknown | Non-cold enters Unknown |

| Event | LP Running | Interrupt wait | PMU sleep | Faulted |
| --- | --- | --- | --- | --- |
| HP kick or consumption | Rescan durable words after clearing kick | IRQ returns to rescan | Bit 0 restarts or resumes and rescans | No reply |
| UART/IO/target 1 | Capture then mask/clear | IRQ 30 remains masked until service | Enabled source resumes service at startup | No application delivery |
| Event at LP sleep boundary | Check raw enabled sources under local mask before WFI or PMU request | Pending IRQ exits wait | Enabled PMU latch wakes. Capture before clear | Ignore |
| Modem assertion (bit 4) | Vector captures nothing; IRQ 30 stays masked until service | Ends the wait; foreground rescans and waits again | Not a wake source | Ignored |
| Trap, panic or unhandled IRQ | Capture terminally | Capture on entry or exit if a fault occurs | Dispatch only on execution | Preserve first fault |
| HP reset, reject or independent HP wake | LP keeps running | Stay in wait absent own IRQ | Remain asleep absent own wake source | Preserve records |
| HP stop | Mask wake and request PMU sleep | Same | Same, resubmit sleep after a transient wake | Same, retain fault |

### Entry points × phases

Apply both axes. “Drain” and fault inspection run after startup publishes the matched Awake
phase. Preflight failed and Cold setup failed allow only cached boot evidence and startup errors.

| HP call | Boot | Awake | Entering | Deep | Unknown | Stopping | Stop requested |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Attach or load | Match to attach, proven cold to load | Already attached | Busy | HP off | LpResetRequired | Busy | LpResetRequired |
| Wake cause, drain, fault inspection | Capture cause. Drain and fault inspection wait for Awake | Run | Sleep owner captures only | HP off | Cached raw diagnostics only | Cached evidence only | Cached evidence only |
| Deep entry | Busy | PMU transaction | Busy | HP off | LpResetRequired | Busy | LpResetRequired |
| HP kick | First kick belongs to cold startup | Run | Busy | HP off | LpResetRequired | Busy | LpResetRequired |
| IRQ routing | Internal, enable on match/cold launch | Source-13 service owns routing | Sleep owner re-arms on rollback | HP off | Matrix masked | Matrix masked | Matrix masked |
| Stop | Busy | Mask wake and request PMU sleep, or `DebuggerAttached` for the debug profile or an active debugger | Busy | HP off | LpResetRequired | Idempotent | Idempotent |
| LP-affecting HP configuration | Startup skip-list | Descriptor checks | Guarded sleep owner only | HP off | Block all LP writes | Block all LP writes | Block all LP writes |
| HP `system.restart()` | Restart HP | Restart HP | Restart HP | HP off | Restart HP with identity still unknown | Restart HP | Restart HP with identity still invalidated |

Restart is a terminal HP operation. Application restart uses the RTC watchdog's
flash-boot protection and follows the ESP-IDF restart sequence. The guarded IRAM
function `reset_companion_bench` mirrors application restart preparation, including
enabling the modem analog I²C clock for the stock bootloader's `regi2c_enable_block()`.
It feeds the live watchdog immediately before the ROM CPU reset. That reset
preserves LP SRAM, LP timers and wake selection. If ROM returns, the bench waits
in IRAM for the watchdog's system reset. [ESP-IDF REGI2C source][idf-regi2c]
[ESP-IDF restart implementation][idf-restart] [TRM v1.2 Table 15.2-1][trm]

Sleep and stop injection hooks take no watchdog
handle. On an intentionally invalidated restart, the bench keeps the deadline while it
verifies the retained attempt and captures LP state. Ordinary Unknown startup leaves
the watchdog untouched.

| Call | LP Running | Interrupt wait | PMU sleep | Faulted |
| --- | --- | --- | --- | --- |
| HP attach and inspect | Run | Run | Run | Inspect fault or incomplete state |
| HP deep entry | Run | Run | Run in PMU profile | Raw trap check returns `Rejected` |
| HP kick | Hint | IRQ | PMU wake | Unanswered |
| HP IRQ routing | Source 13 | Source 13 | Source 13 | Mask exception after capture |
| HP stop | Mask wake and request PMU sleep | Same | Same | Same, retain fault |
| LP source service, target-1 rearm, publish | ISR captures and masks/clears, foreground handles | Capture on return | Capture at restart | Unavailable |
| LP WFI or PMU sleep | Check pending work and STORE9 policy | Already waiting | Already asleep | Terminal park only |
| LP trap | Capture | Capture on execution | Unavailable until execution | Preserve first fault |

Companion raw API calls follow these compile-time rules. Private register helpers are
used only through the guarded paths above.

| Raw calls | Companion disposition |
| --- | --- |
| `lp_core.load`, `start`, `halt` | Compile errors. Boot owns cold load/start. LP uses the guarded WFI or PMU path. |
| `lp_core.wake`, `stop` | HP only. Map to guarded application kick and asynchronous stop. |
| `lp_core.acknowledge_hp_wake`, `etm_wakeup_pending`, `acknowledge_etm_wake` | Compile errors. LP service clears HP kick before the input read; companion ETM is unavailable. |
| `Mailbox.write`, `Mailbox.read` | Raw access is a compile error. HP input access, LP publish and HP drain are directional. No public LP→HP trigger or acknowledgement bypass. |
| `lp_io.apply/release`, `lp_uart.apply`, `lp_i2c.apply` | Compile errors from LP and for declared HP resources. HP cold setup is internal. LP IO input and output data access is LP-only and requires the respective declared direction. UART/I²C transfer calls, including `lp_i2c.probe`, require LP and the declared device. |
| LP CPU IRQ enable/disable, user exception handlers | Public local delivery controls and user vectors are compile errors. Foreground restores delivery through `service_complete()`. |
| `lp_timer.now`, `sleep_c6.rtc_ticks` | Shared read routine. The public HP call requires Awake and LP requires Running. Cold calibration and the sleep transaction use the internal snapshot routine. |
| `lp_timer.pending/arm_after/acknowledge/disable` | Target 1 is LP-only. Pending is a non-clearing status read. Arm, clear and disable go through LP source service. Target 0 stays HP-only. |
| HP RNG, ADC analog operations, slow-clock calibration, RTC and super watchdog, watchdog recovery record | HP owns these writes in Awake. ADC sampling also checks ownership of the selected pad. During startup and Entering, only the startup or sleep transaction may change its watchdog and retained recovery state. Sleep trace callbacks cannot access the raw guard. The early watchdog shutdown is internal in companion builds. |
| HP ETM configuration, clock and reset | HP Awake owns channel configuration, both enable and disable commands, GPIO bindings and ETM clock/reset changes. The combined clock-enable/reset-release call holds the same HP critical section across its phase check and both writes. Applying an LP wake task or enabling an existing LP wake route is refused. Binding LP-owned pads is refused. |
| `sleep_c6.enter_deep_sleep` / `enter_light_sleep` | Deep takes the companion config type and always uses the companion transaction. Legacy `Config`, including `lp_core=false`, and light sleep are compile errors. |
| `sleep_c6.release_ext1_holds_at_startup` / `probe_registers` | Both raw calls are compile errors. Matched startup does scoped cleanup internally. Setting `release_ext1_holds_at_startup = false` is a compile error. The legacy probe can write calibration routing and UPDATE. [TRM §§7.9, 12.10.2][trm] |

### Timing budget and spec rules

Both cores read BUF0 high, low, high with ordered MMIO and local interrupts masked.
TRM §12.4.3 defines BUF0 as the count captured for the newest trigger. Equal highs bracket
the low word in a coherent snapshot. A mismatching pair is discarded. After obtaining a
coherent baseline, issue UPDATE strobes and require a coherent positive modulo-48-bit
advance from that baseline. That advance witnesses a capture. A peer strobe is also a
valid witness. Software retries against an HP SYSTIMER or LP active-cycle deadline.
A deadline failure panics before returning a value. The algorithm does not depend on
an arbitration bound or a fixed number of attempts. `now()` and `rtc_ticks()` retain
their infallible types. [TRM §§12.4.3, 12.10.3][trm] [IDF `rtc_timer_ll.h:35–48,117–123`][idf-rtc]

| Operation | Bound and outcome | Source |
| --- | --- | --- |
| RTC read and compare | Observe a new coherent capture before the local deadline. Peer fault has no effect. Compare uses modulo 48-bit positive intervals below `2^47`. Preserve a due expiry instead of sleeping across it. | TRM §§12.4.3, 12.10.3. The retry deadline is policy. |
| LP target-1 rearm and PMU entry | Recheck the distance to target immediately before PMU entry. Allow eight ticks for the WFI-only profile. Reserve 2048 ticks for PMU sleep, covering programmed 450 µs minimum sleep, 500 µs analog wait, the 255-cycle stall delay and local work at the permitted clock ranges. If the guard would be crossed, use WFI and preserve the compare event. | TRM §§3.9.2, 12.4.2.5, 12.4.3. IDF `pmu_sleep.c:196–215,235–236`. |
| HP sleep request and SRAM mux | Existing calibrated Q13.19 PMU waits and timer guard. Bound the SRAM mux poll by HP SYSTIMER. | TRM §§3.9.2–3, 5.3.2, 12.4.2.5, 12.10.1. IDF `pmu_sleep.c:196–215,328–350`. |
| HP stop remask | Wait for the five-instruction LP window using the retained calibrated RC_FAST period and the pipeline, bus and clock allowances above. Then clear wake selection and resubmit sleep. | TRM v1.2 §§3.9.2, 8.2.4.2, 12.4.2.5, 14.3.6. The ELF checker pins the instruction sequence. |
| Canary START and sleep entry | Start replay writes for up to 1.5 s under the 450,000-slow-tick RWDT deadline. Each write gets 100 ms and is followed by a 250 ms retry interval. A write timeout is retained and sleep entry proceeds. Signal LP at the PMU request so its entry witness uses its full cycle budget. | Replay timing is bench policy. TRM v1.2 §§8.2.3, 15.2.2. |
| Fault read or result service | SYSTIMER deadline after software or trap notification. Incomplete fault returns unavailable. An incomplete result remains pending for a later doorbell or a direct scan. No acknowledgement wait. | Foreground policy. |
| Modem assertion while LP is in interrupt wait | Unbounded by LP: each pass ends WFI at once, so the companion runs without idling until HP services the radio event. HP interrupt latency is the bound. Owned events are still serviced on every pass. The same holds for a PMU-sleep companion whenever it takes an interrupt wait. Bit 4 does not stop it from reaching PMU sleep, and it stays asleep because bit 4 is not a wake source. | Measured with `selftest_lp_ieee802154`. The companion can mask only `mie[30]`, which all LP sources share. |
| LP idle and I/O | WFI/PMU idle is a phase, with no synchronous peer wait. Applications needing a finite rescan arm target 1 with HP kick enabled. If HP is unavailable the slot stays busy and accumulation can continue. I/O and optional dump use an absolute wrap-safe LP `mcycle` deadline below `2^31` cycles, independent of peer doorbells. | TRM §§3.2.2, 3.9, 27.4, 29.4–6. |

| Rule | Check |
| --- | --- |
| TRM §§3.3, 3.7.1, 5.3.2 and errata CPU-206/CPU-863. Verify layout, reserved ranges and publication order. | `lp_companion_abi.zig` layout assertions, paired image and record tests. Bench variants exercise live publication. |
| TRM §§8.1.3, 12.4.2 and IDF `soc_caps.h:557`. Retain boot identity and preserve causes if the live status changes. | `lp_companion_abi.zig` boot classification and STORE9 attribution tests. |
| TRM §§7.7, 12.4.3, 27.4.8. Disjoint resources and independent targets with bounded RTC reads. | `lp_companion_abi.zig` descriptor and RTC coherence tests. `test-lp-deep` compiles the refused uses. |
| NXP UM10204 §§3.1.6, 6.1 Table 10. Standard-mode I²C at most 100 kHz with complete acknowledged samples only. | Cold calibration validates the LP timings. The I²C test checks NACK, a below-threshold sample and an acknowledged threshold result. |

## Prior art

The C6 HAL and port examples supply flash boot, RTC recovery and LP image embedding.
ESP-IDF loads and runs LP on cold boot, shares variables, triggers HP from LP, then checks
the cause on HP boot. See [IDF `gpio_wakeup/main/lp_core_gpio_wake_up_example_main.c:51–81`][idf-gpio],
[`gpio_wakeup/main/ulp/main.c:13–16`][idf-gpio-lp] and
[`lp_core_utils.c:110–120`][idf-util]. The reference is ESP-IDF v6.1.1. The vendor's
current C6 TRM listing remains v1.2 and the silicon errata reference is v1.3.
[Espressif technical documents][catalog] [Errata][errata]

### Reference refresh from ESP-IDF v5.5.1 to v6.1.1

| Source and delta | Companion decision |
| --- | --- |
| `sleep_modes.c:585–605,1877–1907,3055–3067`, C6 `pmu_sleep.c:283–334`, `pmu_param.c:352–366` add LP RC_FAST gate/bias policy and change LP memory sleep mode | Apply the retained LP plan above. Combine bias fields and limit LP sleep bias writes to their owning mode per `pmu_init.c:88–96,122–133`. Keep existing calibration and ordinary sleep vectors. |
| `sleep_modes.c:1043–1051,1780–1855,2462–2657` adds optional trap wake, expanded cause decoding and STORE9 fallback | Enable trap for the companion. Retain directional latches through HP entry, preserve simultaneous causes and track backup validity. |
| `sleep_modes.c:2014–2053,2190–2330` adds explicit RTC mux and GPIO hold/status handling | Keep direct C6 EXT1 mapping and use LP edge latches for companion input. |
| `sleep_modes.c:737–761,1153–1172,1399–1627,3087–3183` changes watchdog monitor, clock/UART handoff, flash/cache and boot policy | Keep existing C6 standalone boot, bounded guard, rollback and USB policy. Vendor RTOS retention, PVT and new wake families are outside this profile. |
| `lp_core.c:111–199,202–313,315–371` adds boot and debugger policy, segmented image support, cause backup and IRQ helpers | Keep the fixed C6 raw LP-only image and validated copy. Adopt the debugger decision, backup format and directional IRQs. C6 `lp_core_ll.h:25–163` retains the same definitions. |

`sleep_modes.c` and C6 PMU sources are under [`components/esp_hw_support`][idf-sleep].
`lp_core.c` and LP-side sources are under [`components/ulp/lp_core`][idf-lp].
C6 LL and SoC definitions are under [`components/hal/esp32c6`][idf-hal] and
[`components/soc/esp32c6`][idf-soc].

### C6 parity with ESP-IDF v6.1.1

| Feature and reference | MicroZig disposition |
| --- | --- |
| Load, run, stop and first timer alarm, `include/ulp_lp_core.h:20–65` | Existing primitives plus validated companion boot. Preserve async stop and explicit target-1 rearm. |
| Both software IRQ directions, `lp_core.c:348–371`, `lp_core_utils.c:202–232` | Keep HP kick, add LP publication and HP drain, share the LP cause-capture path between IRQ and wake handling. |
| Cause capture, sleep/halt and delays, `lp_core_utils.c:38–106,122–182` | Capture before clearing, preserve STORE9 and keep separate WFI and PMU paths. Use bounded I/O timing. |
| UART, GPIO, timer, I²C and ETM, `soc_caps.h:74–78,554–558` and `examples/system/ulp/lp_core/` | Support UART match, GPIO edge, timer counting and I²C threshold examples. Keep HP-dependent ETM in legacy awake/light use. |
| Trap, panic and printing, `vector.S:96–124`, `Kconfig:143–184` | Retained first-fault capture and optional bounded UART dump. General printf, HP console forwarding and C UBSan are outside scope. |
| Shared memory, critical sections and hardware mailbox, `components/ulp/CMakeLists.txt:55–57,90–97` | Linked layout, single writers and local interrupt masks. C6 lacks the IDF hardware mailbox capability. |
| Build embedding, `cmake/IDFULPProject.cmake:258`, and debugger behavior, `lp_core.c:139–169,328–345` | Keep Zig binary embedding and LP ELF symbols, with fixed paired layout and debugger-aware reset. |
| HP-memory image, LP PMP and other chip peripherals, `Kconfig:95–111,132–141`, `components/ulp/CMakeLists.txt:73–88` | Companion code and data reside in LP SRAM. C6 LP has no LP PMP, LP ADC, LP SPI, touch or VAD capability in `soc_caps.h`. |

## Shared patterns

- [ESP shared registers](esp-shared-registers.md) supplies MMIO and bounded snapshot patterns.
- [Interrupts](interrupts.md) supplies local ISR ownership and deferred foreground dispatch.
- [ESP32-H2 sleep](esp32h2-sleep.md) supplies retained boot evidence and USB recovery.

## Evidence

### Opt-in and byte identity

Both HP and LP opt in through the image-root `lp_deep_companion` declaration. LP also installs
the companion panic handler. Both images provide the
same descriptor through HAL options. The LP binary embeds its normalized descriptor at offset
`0x84` followed by the linker BSS-end address. HP validates both before copying. Trap wake is
mandatory. The kick-only PMU debug profile and UART fault output default off.

Build the baseline and implementation using pinned Zig, identical flags and packages, and
fresh outputs. Run `zig build -Doptimize=ReleaseSmall` under `examples/espressif/esp` for both.
Compare all pre-existing ELF allocatable sections, flash images, legacy LP raw binaries and C3/H2
controls. Verify each flash image's segment checksum and appended digest. Compare every byte
outside those two fields and the embedded ELF hash. Compare the installed ELF by its allocatable
sections. The opted-in ELF must resolve
the descriptor, BSS bounds and fault stack inside LP memory.

The ESP examples' `zig build test` checks vector routing, the IRQ stack handoff and the
PMU sleep-request sequence in ReleaseSmall LP fixtures. The install step checks each
selected companion ELF at its chosen optimization level. The checker requires the stack
restore immediately before `mret` and pins every instruction of the masked sleep request
in images whose descriptor enables PMU sleep.

### Bench cases

The HP bench owns a tagged journal word at LP SRAM offset `0x3ffc`, outside the cold
loader's clear range. ESP32-C6 TRM v1.2 §8.1.1 preserves internal memory across system
resets, including the RWDT system reset in Table 8.1-1. The journal distinguishes a
fresh run from recovery even when both boots report the same reset cause. Each HP boot
consumes any pending continuation and increments the retained boot count before LP
startup. A fresh run starts with its retained evidence marked invalid. Once LP
startup succeeds, HP clears the reset attempt, reset step and sleep step, then marks
the evidence valid. A watchdog during cold preflight or loading cannot attribute
prior SRAM contents to this run. A deep continuation requires the request marker,
reset `0x05` and matching
LP identity. A software-reset continuation requires the fenced trigger marker, the
expected cause and the expected identity classification. The canary requires the
retained setup and LP entry witness with its RWDT reset.
[TRM v1.2 §8.1.1 and Table 8.1-1][trm]

A run gets at most four boots and one software reset injection. An unexplained reset
or a boot after the limit or terminal verdict skips test dispatch and LP startup. HP
enables USB, refreshes the awake deadline, and stays awake feeding it while replaying the
verdict and retained evidence. The journal stays marked until the next fresh run.
Each console write is bounded. The host journal tests cover fresh dispatch,
software-reset and watchdog continuations, recovery without re-entry and both
the boot and reset attempt limits.

The wired runner starts a fresh Pico trial before sending the same ID to the HP
bench. The GPIO deep-sleep cases reuse the LP deep-entry witness on GPIO0,
which gates the Pico's first GPIO2 edge. The LP IRQ cases advance on the HP
console's two stimulus ordinals tagged with that ID. HP budgets the ID and each
stimulus wait separately. The I²C target changes values by read count. The
runner requires the ESP verdict and Pico records to carry the same trial ID
and end in `END`. The live and offline readers require a fresh, complete Pico
snapshot. A complete ESP failure before ID acceptance ends the run in either
host phase. On exit the runner sends an idempotent idle command and retries
transport errors within a bounded window, requiring the matching acknowledgement.
Power-on runs challenge the firmware after the operator prompt. The response
binds the reset cause, an LP timer sample and the complete verdict to that
challenge. The runner compares a conservative bound on the boot's age against
the time between the prompt and challenge submission. USB inventory only
helps locate the device.

| Scenario | Assertions and accepted outcomes |
| --- | --- |
| Recovery canary | Cold setup leaves HP with no PMU wake source. Require the recorded setup, LP entry witness, watchdog reset `0x10` and cold classification in the replayed report. |
| Lifecycle, target-1 IRQ | (1) Target-1 vector capture, disarmed compare, bit 11, result and unchanged LP start count. (2) Repeat deep wake and verify LP progress without reload. (3) HP-only reset attaches with empty wake cause and unchanged LP clocks, pads and compare setup. Check the LP IO gate and round-trip an unclaimed pad through apply and release on cold launch and attach. |
| Lifecycle, target-1 PMU sleep | (1) HP target 0 supplies a wake-cause bit that LP cannot reassert. Require the bit immediately before the LP PMU request, at the following target-1 restart and on HP. (2) In a separate deep-sleep cycle, target 1 restarts LP and it publishes. Require STORE9 `0x1001`, an idle target 1 and decoded bit 11 with bit 31 unknown. (3) Next publication clears the old backup. |
| Boundary, LP result, before request / at request | (1) Before request: `Rejected`, the pre-request software latch and readable result. At request: PMU bit 11 reject evidence or deep boot with bit 11, plus the readable result. Each injection is a separate variant. |
| Boundary, synchronous trap, before check / after check | (1) Before check: `Rejected` with raw exception. After check: hold the fault software doorbell until acceptance and require deep boot with bit 12 and fault record. Bit 11 is optional after release. Each injection is a separate variant. |
| Independent wake, active interrupt-wait companion | (1) Target 0 alone wakes with bit 4. (2) After LP witnesses HP deep entry, it raises GPIO0 and the Pico raises GPIO3 alone. Require bit 1 and EXT1 status `0x08`. HP asks LP to lower GPIO0 so the peer drops GPIO3. (3) After the final pending check, HP asks LP to raise GPIO0 again. The peer drives GPIO2/3 with one write and allows its SIO inputs to settle before checking the pad levels. Require exactly one LP GPIO2 capture and one consumed result in either the rejected or woke outcome. The hardware capture and PMU evidence determine the verdict. Verify LP pad configuration and progress throughout. |
| UART detector, IRQ / LP PMU | LP raises GPIO3 only after HP requests entry and XTAL powers off. The peer starts `LP?` after observing this witness and strobes GPIO2 after TX. After a quiet interval it sends `LP!`, then strobes GPIO0 after the final stop bit. LP checks both completion strobes and XTAL-off before waking HP. After HP consumes the result, an HP restart tests drain before rearm. GPIO1 marks the closed gate. Require the match sent then to reach the RX FIFO without causing another result. After rearm, the peer waits for a new GPIO3 entry witness and strobes GPIO0 after sending the fresh match. Matches already captured at the start of the entry work batch or latched across the GPIO3 transition fail before crediting a result. Each wake requires its result and bit 11 plus the selected LP IRQ or UART-only PMU restart capture. |
| UART preflight calibration timeout | Require `Timeout` before any LP SRAM, pad, peripheral gate or detector writes. |
| Power-on o-code snapshot timeout | Force the calibration snapshot to time out on XTAL. Require the saved HP clock configuration, Cold setup failed with `Timeout`, and no published or kicked image. |
| GPIO edge / I²C threshold | GPIO (1) selected edge yields pin payload and bit 11, with a GPIO vector capture per edge, including in the pulse variant. I²C (1) NACK and a below-threshold sample leave HP asleep, (2) equality yields the exact complete sample and bit 11. |
| Fault, synchronous trap / Zig panic / Zig safety panic / unhandled IRQ / polled unowned source | (1) In each separate run require bit 12 with optional bit 11, an immutable first record of the right kind and no further LP progress. Illegal write to `mvendorid` gives label PC and illegal-instruction cause. Both panic variants invalidate the normal stack before entering their respective handler and compare the retained PC to the handoff instruction address. The synchronous trap and unhandled IRQ records must match independent hardware CSR reads before any deliberate terminal trap. The polled variant reports its source mask and zero CSR fields. Each capture witnesses the emergency stack. |
| Fault capture delayed, before / after read deadline | (1) Boot with bit 12. In one variant commit before the deadline and require the record. In the other hold commit through deadline and require `fault_record_unavailable` with raw evidence. Release the commit and check the first record. |
| Shared HP IRQ, awake / attach / rollback | In each phase run two cold variants. (1) Stage unread software and exception together, or inject exception while software delivery is masked for drain. Awake variants require ISR capture of each source. Rollback uses a pending software latch at the final pre-request check. Attach and rollback must witness masking before global interrupts resume. Both drains witness the exception still masked before interrupts resume. Release the LP terminal doorbell between drains and require one fresh software ISR and no new exception capture. |
| LP IRQ 30, kick / UART / GPIO / target 1 | (1) Inject the selected source during WFI. Require a vector capture of the selected source before foreground publishes. Hold the first UART result through a target-1 retry and count any retry vectors separately. Wait for LP to service the drain acknowledgement, settle any UART retry and return to WFI before sampling the next counter baseline. Exercise the same source again after its hardware latch is clear and delivery is rearmed. |
| HP radio beside the companion, interrupt wait / PMU sleep | Each variant first trades inputs with the radio off, then sends broadcast 802.15.4 frames and trades an input after each, then holds off the HP radio interrupt from before each transmission starts until after it completes, and requires the companion's answer within that window, with bit 4 asserted at the kick and at the end of the window. Before every kick, wait until the companion's status in LP RAM shows it back in a wait since the last drain and unchanged, because a drain also rings it. Require every answer, every frame sent, no LP fault, and per exchange exactly one LP restart from that wait in the PMU variant and none in the interrupt-wait variant. Report the LP passes that found no work, which bound the cost of modem assertions. |
| Ordinary timer IRQ with debugger attached | Require the selected timer and kick wake mask, then repeat the target-1 vector and rearm checks in WFI without an LP restart. |
| Ordinary timer PMU with debugger attached | Require `stop()` to return `DebuggerAttached` with the awake phase, retained state and PMU policy preserved. Then require the declared wake mask, reset-at-sleep and a timer-only PMU restart capture on each trial. |
| Debugger attached / detached, HP awake | Both variants require `stop()` to return `DebuggerAttached` while preserving the awake phase, retained state and PMU policy. Then require a real LP PMU sleep to resume at the breakpoint with context intact when attached, or restart at the vector when detached. HP deep entry returns `DebuggerAttached` in the attached variant. |
| Cold-only load, attach / mismatch / interrupted stop / power cycle | (1) While HP is awake with USB attached, select and hold GPIO3 and inject the CPU reset. Require `0x0c`, the retained trigger marker, LP starts still equal to one and startup releasing exactly the selected hold. On CRC mismatch, or same-image reset after stop invalidation but before the stop sleep request, require Unknown and `LpResetRequired` with bank and pads untouched. For the power-cycle variant first stage the old EXT1 selection and hold, then reset HP into Unknown. After a power cycle with the verification strap asserted, load the intended image and configure the former EXT1 pad. Each scenario is a separate variant. |
| Stop, Running / Interrupt wait / PMU sleep / Faulted | (1) Observe the named LP phase, arm the ETM clock-start witness while HP is awake, then call `stop()`. For Faulted, trap before the PMU sleep strobe. Require no active heartbeat, no unsolicited clock start and no pending kick. Issue a bench-only HP doorbell and require a zero wake mask, unchanged heartbeat, start count, result and fault bytes, and no LP clock-start event. Then enable only HP wake and require a clock start as a positive control before masking wake and requesting sleep again. |
| Stop, concurrent PMU request | Let LP handle the startup kick and enter PMU sleep before publishing the report. The rendezvous must follow acknowledgement of the consumed report. Release LP as HP prepares the first stop write and check the same post-stop doorbell and retained records. Log the mask before the final write and require a zero final mask regardless of which request won. |
| Stop, wake accepted before the final write | Accept the kick mask restored by LP's stale sleep write. If the mask is zero, replay the stale write. Verify the restored mask and issue a doorbell before the final write. Report the samples before masking and remasking, and the readback after any replay. A missing sample is reported as unsampled. Require the ETM clock start and a kick-only PMU restart. LP stays running in a bounded bench loop without requesting sleep. After HP resubmits sleep, require the same quiet interval, masked doorbell and positive control as the other stop fixtures. |

The late-trap test hooks the point after the final raw check. Its bounded LP hook defers only
the software trigger long enough to isolate bit 12; the synchronous exception remains real.
The host test for RTC snapshots interleaves captures at each read of high, low and
high again, across low-word rollover and full-width wrap. Matching high words
identify the capture that supplied the low word. A change in the high word
forces a retry, and an unchanged or backward sample cannot establish progress
from the baseline. The production reader bounds those retries with a local
cycle deadline. The TRM documents read-only capture buffers and programmable
compare targets, with no counter or snapshot preload. [TRM v1.2 §§12.4.3,
12.10.3 and RTC timer register summary][trm]

The host UART preflight test exercises the production wafer-revision check with
v0.0 and later eFuse values. Its compile-time assertion requires the UART
match descriptor to be refused on v0.0.

For ordinary debug timer, debugger attach/detach and UART PMU trials, wait
for a new idle request relative to the previous operation. Allow the programmed stall
interval to finish and arm a fresh `ULP_EVT_START_INTR` witness via an HP GPIO ETM task.
Require the event after each command kick.
The GPIO witness has a 10 ms deadline and the debug timer compare is at least 32 ms from
arming at the maximum allowed slow clock. The debug profile also requires the matching
kick capture at the reset vector or continuation. The ordinary timer and UART still
require their own later source-specific restart captures. The UART fixture retains the
two command-kick witnesses across HP resets. PMU stop starts from a fresh post-drain
sleep request. `LP_STOP` records power before and after stop, wake selection and the fault record. A committed
illegal-instruction record in the faulted fixture must still name `lp_bench_illegal`.

In the STORE9 case, give LP a bounded window to save bit 11 on a target-1
rescan. LP leaves the compare disarmed after the save. Read the real live cause
and STORE9 before draining the original result. The host ABI test requires
STORE9 to supply bit 11 for an outstanding matched PMU-sleep result with
both live reads zero. It also requires the decoder to ignore that backup
after the result is consumed. [TRM v1.2 §§3.8–3.9, 11.3.2–5][trm] [IDF `soc_caps.h:557`][idf-soc]

`LP_HP_RESET` records the last retained step and prior sleep milestone.
Fence the `trigger` marker before restart. HP capture preserves the prior
marker and records startup before taking its snapshot. A successful
injection prints `reset=0xc` and `step=trigger`. RWDT `0x10` with `trigger`
means the application capture hook did not record startup. `hp_startup`
identifies a later stall. Code `0x01` identifies a chip reset and `0x0f`
selects cold startup. Brownout reporting validates retention when the journal
at `0x3ffc` has the current image's tag and marks its evidence valid, and the
attempt word at `0x3ff0` has the image's reset tag and the expected attempt
value. Both inputs are captured before startup can change them. Later attempts
on the same boot cannot change the brownout report. [TRM v1.2 §8.1.3 and Table 8.1-1][trm]

### HP timer wake across LP PMU sleep

On this silicon, an LP PMU sleep request leaves the HP timer wake cause latched
in `PMU_SLP_WAKEUP_STATUS0`. Target 0 wakes HP and is then disarmed, so the
timer wake cannot reassert. The live bit is checked before the LP sleep request,
at the timer-only target-1 restart and on HP afterward. The request uses an
armed compare with no pending expiry or STORE9 backup. ESP-IDF saves the HP wake
cause before LP sleep and falls back to STORE9 when the live cause is zero.
[TRM v1.2 §§3.9.2, 12.10.3 and Table 12.4-1][trm]
[IDF LP sleep entry][idf-util] [IDF HP cause decoder][idf-sleep]
[IDF PMU register accessor][idf-c6-pmu-ll]

[idf-c6-pmu-ll]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_pmu/esp32c6/include/hal/pmu_ll.h#L551-L554
[idf-regi2c]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_regi2c/esp32c6/regi2c_impl.c#L80-L85
[idf-boot-c6]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/bootloader_support/src/esp32c6/bootloader_esp32c6.c#L167-L172
[idf-boot-wdt]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/bootloader_support/src/bootloader_init.c#L76-L110
[idf-boot-wdt-init]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_wdt/wdt_hal_iram.c#L32-L40
[idf-boot-exit]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/bootloader_support/src/bootloader_utility.c#L1179-L1186
[idf-boot-wdt-config]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/bootloader/Kconfig.projbuild#L281-L320
[idf-boot-entry]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/bootloader_support/src/bootloader_utility.c#L1143-L1163
[idf-restart]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_system/port/soc/esp32c6/system_internal.c

[riscv]: https://docs.riscv.org/reference/isa/priv/machine.html
[trm]: https://documentation.espressif.com/esp32-c6_technical_reference_manual_en.pdf
[catalog]: https://www.espressif.com/en/support/documents/technical-documents?series=ESP32-C6+Series&type=modules
[errata]: https://documentation.espressif.com/esp-chip-errata/en/latest/esp32c6/index.html
[idf-lp]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/ulp/lp_core
[idf-ulp]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/ulp/lp_core/lp_core
[idf-util]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/ulp/lp_core/lp_core/lp_core_utils.c
[idf-hal]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/hal/esp32c6/include/hal
[idf-soc]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/soc/esp32c6
[idf-sleep]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/esp_hw_support
[idf-pmu]: https://github.com/espressif/esp-idf/tree/v6.1.1/components/esp_hw_support/port/esp32c6
[idf-reject]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hw_support/include/esp_private/esp_pmu.h#L140-L160
[idf-rtc]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_rtc_timer/esp32c6/include/hal/rtc_timer_ll.h#L117-L123
[idf-rwdt]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_system/test_apps/esp_system_unity_tests/main/test_reset_reason.c#L271-L296
[idf-rtcio]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/esp_hal_gpio/esp32c6/include/hal/rtc_io_ll.h
[idf-lp-intr]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/ulp/lp_core/lp_core/lp_core_interrupt.c#L74-L81
[svd]: ../../port/espressif/esp/src/chips/ESP32-C6.svd
[idf-gpio]: https://github.com/espressif/esp-idf/blob/v6.1.1/examples/system/ulp/lp_core/gpio_wakeup/main/lp_core_gpio_wake_up_example_main.c#L51-L81
[idf-gpio-lp]: https://github.com/espressif/esp-idf/blob/v6.1.1/examples/system/ulp/lp_core/gpio_wakeup/main/ulp/main.c#L13-L16
[store9]: https://github.com/espressif/esp-idf/blob/v6.1.1/components/hal/esp32c6/include/hal/lp_aon_ll.h#L75-L105
