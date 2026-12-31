# ESP32-S31 peripheral phase

Covers: port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/drivers.zig, port/espressif/esp/src/hal/clocks/esp32_s31.zig, port/espressif/esp/src/hal/system/esp32_s31.zig, port/espressif/esp/src/hal/gpio/esp32_s31.zig, port/espressif/esp/src/hal/i2c.zig, port/espressif/esp/src/hal/i2c/, port/espressif/esp/src/hal/s31_bus_logic_test.zig, port/espressif/esp/src/hal/spi.zig, port/espressif/esp/src/hal/spi/, port/espressif/esp/src/hal/ledc/, port/espressif/esp/src/hal/rmt.zig, port/espressif/esp/src/hal/rmt/, port/espressif/esp/src/hal/timer.zig, port/espressif/esp/src/hal/timer/, port/espressif/esp/src/hal/gdma.zig, port/espressif/esp/src/hal/gdma/, port/espressif/esp/src/hal/gpio/s31_signals.zig, port/espressif/esp/src/hal/adc/, port/espressif/esp/src/hal/regi2c_s31.zig, port/espressif/esp/src/hal/twai/, port/espressif/esp/src/hal/i2s.zig, port/espressif/esp/src/hal/pcnt.zig, port/espressif/esp/src/hal/pcnt/, port/espressif/esp/src/hal/mcpwm/, port/espressif/esp/patches/esp32_s31.zon, examples/espressif/esp/src/selftest_s31.zig, examples/espressif/esp/src/s31_dma_checks.zig, examples/espressif/esp/src/s31_timer_checks.zig, examples/espressif/esp/src/s31_rmt_checks.zig, examples/espressif/esp/src/s31_i2c_checks.zig, examples/espressif/esp/src/s31_spi_checks.zig, examples/espressif/esp/src/s31_ledc_checks.zig, examples/espressif/esp/src/s31_pcnt_checks.zig, examples/espressif/esp/src/s31_mcpwm_checks.zig, examples/espressif/esp/src/s31_adc_checks.zig, examples/espressif/esp/src/s31_twai_checks.zig, port/espressif/esp/src/hal/i2s/, examples/espressif/esp/src/s31_i2s_checks.zig

Status: reviewed design for [bring-up phase 4](esp32-s31.md#phases-2-and-later).
The implemented steps cover `clocks.PeripheralLease`, `gpio.signals`, finite SRAM
GDMA on HP AHB, AXI and LP AHB, the four TIMG timers, RAM-mode RMT with
the board LED, the HP I2C master with the portable adapters, the GPSPI2/3
CPU-buffer master with `SPI_Device`, SPI transfers over AXI GDMA, LEDC
fixed-duty PWM, PCNT polled pulse counting, MCPWM with capture and one-shot braking,
ADC one-shot and finite scans with internal calibration, polled classical CAN on
both TWAI instances, and finite Philips stereo I2S on both instances.
Later steps remain planned.

## Purpose

Extend the existing ESP HAL with core-0-owned S31 peripherals. Keep portable
I2C/SPI consumers working through existing interfaces. Bring up clocks and the
three PDMA buses before their clients; drive the Zero's RGB LED with RMT.
The initial scope is bounded transactions and finite streams, with explicit
stop/recovery. Continuous audio, FD CAN frames, LP-core peripheral ownership,
sleep retention and PSRAM DMA are later extensions with their own review.

### Sources and citation convention

**TRM** means ESP32-S31 TRM pre-release v0.2, using the printed chapter numbers
(the publication-status front matter uses different numbers). **IDF** means the
specified ESP-IDF **v6.1.1** reference; all IDF paths below are relative to its
`components/` directory, except the explicitly named example. Register layout, clock/reset and matrix chapters absent from this TRM are
resolved by these IDF files and lines.

A citation such as **I2C:152–172** expands to the file in this table, at those
lines. Citations on a table row cover its hardware facts, not implementation
choices. The IDF split `esp_hal_*` directories contain the target-specific HAL;
`hal/esp32s31/include/hal/` holds CPU/system helpers, not these peripheral LLs.

| Source key | IDF v6.1.1 file |
| --- | --- |
| I2C | `esp_hal_i2c/esp32s31/include/hal/i2c_ll.h` |
| SPI | `esp_hal_gpspi/esp32s31/include/hal/spi_ll.h` |
| LEDC | `esp_hal_ledc/esp32s31/include/hal/ledc_ll.h` |
| RMT | `esp_hal_rmt/esp32s31/include/hal/rmt_ll.h` |
| TIMG | `esp_hal_timg/esp32s31/include/hal/timer_ll.h` |
| TIMG-group | `esp_hal_timg/esp32s31/include/hal/timg_ll.h` |
| GDMA | `esp_hal_dma/esp32s31/include/hal/gdma_ll.h` |
| DMA-map | `esp_hal_dma/esp32s31/include/hal/gdma_channel.h` |
| ADC | `esp_hal_ana_conv/esp32s31/include/hal/adc_ll.h` |
| TWAI | `esp_hal_twai/esp32s31/include/hal/twai_ll.h` |
| TWAI-FD | `esp_hal_twai/esp32s31/include/hal/twaifd_ll.h` |
| TWAI-FD-reg | `soc/esp32s31/register/soc/twaifd_reg.h` (cited by register and field) |
| I2S | `esp_hal_i2s/esp32s31/include/hal/i2s_ll.h` |
| PCNT | `esp_hal_pcnt/esp32s31/include/hal/pcnt_ll.h` |
| MCPWM | `esp_hal_mcpwm/esp32s31/include/hal/mcpwm_ll.h` |
| Matrix | `soc/esp32s31/include/soc/gpio_sig_map.h` |
| IRQ | `soc/esp32s31/include/soc/interrupts.h` |
| Caps | `soc/esp32s31/include/soc/soc_caps.h` |

Board wiring is cited to page 1 of the Waveshare ESP32-S31-Zero schematic, RGB
LED detail, linked from the [port README](../../port/espressif/esp/README.md).
A schematic establishes wiring, not silicon timing or LED protocol tolerances.

## Code map

Paths in this table are relative to `port/espressif/esp/src/hal/`.

| Existing path / symbol | Reuse and S31 boundary |
| --- | --- |
| `clocks/hp_sys_clkrst.zig`, `clocks/esp32_s31.zig:enable, reset, open_gate, release_gate` | Reuse guarded gate operations and qualified parent clocks; extend the S31 module table, never borrow P4 field encodings. |
| `gpio.zig`, `gpio/esp32_s31.zig` | Reuse pad validation, routing save/restore and primary guards; add typed S31 signal identities from Matrix. |
| `i2c.zig:I2C`, `drivers.zig:I2C_Device, I2C_DatagramDevice` | Reuse command builder, vectored transfers, repeated START and error translation; add two HP instances and S31 clock/register binding. |
| `spi.zig:SPI`, `drivers.zig:SPI_Device` | Reuse transfer argument semantics and `DatagramDevice` adapter; add GPSPI2/3 binding and AXI DMA path. |
| `ledc/s31.zig`, `ledc/esp32_s31.zig` | Pure divider, duty and admission rules, with a group owner that powers timers and channels, routes pads and submits updates. |
| `rmt/items.zig:Item, encode_ws2812` (re-exported by `rmt.zig`), `rmt/esp32_c6.zig` | Reuse pulse packing, MSB-first GRB encoding and bounded waits; new S31 channel/event/RAM/clock binding. |
| `timer.zig:Group`, `timer/esp32_c6.zig:read` | Reuse bounded snapshot protocol; S31 leaf adds timer 1 per group and its source/reset binding. |
| `gdma.zig`, `gdma/esp32_s31.zig`, `gdma/s31.zig` | Reuse descriptor-building concepts and finite transfer semantics, not old channel address arithmetic or peripheral IDs; add explicit S31 bus and direction leases. |
| `adc/esp32_c6.zig`, `adc.zig` | Reuse bounded one-shot API shape; S31 analog control, calibration and result decoding are separate. |
| `twai/esp32_c6.zig`, `twai.zig` | Reuse classical frame validation and caller-facing concepts; new S31 backend for TWAI-FD registers, buffers and fault confinement. |
| `i2s.zig` | Keep the C6 finite stereo API shape. [Step 13](#i2s-step-13) binds S31 clocks, pads and HP AHB GDMA. |
| `pcnt/s31.zig`, `pcnt/esp32_s31.zig` | Pure configuration and register words, with a group owner for paused or counting units and polled watchpoints. |
| `mcpwm/s31.zig`, `mcpwm/esp32_s31.zig` | Pure configuration checks and register words, with a group owner for the PWM units, their fault brakes and the capture channels. The `s31_mcpwm_checks.zig` self-test exercises the GPIO matrix loopback. |
| `adc/s31.zig`, `adc/esp32_s31.zig` | Reuse weight folding and voltage fitting for reads and DMA words. The controller owns both SARs and their reference, and keeps the LP AHB GDMA RX channel from first claim until teardown. |
| `regi2c_s31.zig` | Shared masked analog-bus transactions for ADC, PSRAM and the brown-out detector. |
| `s31_adc_checks.zig` | No-wire GPIO voltage, controller lifecycle and TRNG health checks. |

No new `drivers/src/base/` interface is proposed. Existing
`I2C_Device.zig` serves sensors/displays and the ESP I2C adapters;
`DatagramDevice.zig` serves `SPI_Device` consumers, including display/device
transactions. Preserve unshifted 7-bit addresses, combined I2C write/read,
vectored buffer ordering, SPI full-duplex length rules, deadlines and error
mapping described in [base interfaces](base-interfaces.md). Constructing an
adapter is pure; calling its vtable crosses a guarded peripheral entry.
RMT, GDMA, LEDC, TIMG, ADC, TWAI, I2S, PCNT and MCPWM remain concrete HAL APIs.
The portable LED driver's transport is not silently changed to an ESP-specific
base interface; RMT's existing `encode_ws2812` is the initial board path.

S31 uses explicit claim/handle APIs below. The old enum-only peripheral value
is an instance selector, not proof of ownership. Keep C3/C6/H2 signatures intact;
the S31 adapter stores a reference to a claimed handle and retains the portable
vtable signatures. Enabling S31 `hal.drivers` must not enable P4 adapters through
`has_clic`. No adapter owns or silently initializes the bus.

## Invariants

1. Select every S31-only path on `chip == .esp32_s31`. In particular, replace
   `has_clic` unported dispatch only for S31. P4 availability and encodings do
   not change. The common CLIC implementation supplies interrupt routing, not
   evidence that sibling peripheral layouts match.
2. Apply the [multicore ownership boundary](esp32-s31-multicore.md#public-hal-ownership-audit):
   `primary_guard.require_primary` is the first operation of every new hardware
   entry, including init/deinit, clock enable/reset/readback, pin connection,
   configure/setters, start/submit, poll/wait/read/status, stop/cancel/recover,
   interrupt enable/clear and ISR dispatch. Guard before reading a handle or
   singleton metadata, not only before MMIO. Core 1 faults and parks by the
   existing primary-guard policy. It requests work through the doorbell, with
   core 0 owning buffers. Pure constructors, encoders and arithmetic may run on
   either core. Hardware IRQs are routed only to core 0.
3. One stationary caller-owned handle per claimed instance or channel. The
   caller must serialize calls from different tasks on one handle or on
   handles that share a group or channel. The ISR context rules still apply.
   Core-0 critical sections serialize foreground and ISR state on that core.
   Use the [shared-register guard](esp-shared-registers.md) for shared
   clock/reset, interrupt-enable and configuration words. Hold no section over
   a hardware wait, calibration loop, callback or bulk copy. Write exact W1C
   masks; never read-modify-write a clear register.
4. Lease gates independently from reset. Reset a whole block only on its first
   claim, its teardown or an exclusive recovery, with the only lease on that
   block and nothing active in it; ordinary channel acquisition cannot reset a
   sibling. ADC arm and teardown follow [step 11b](#adc-scan-step-11b).
   I2S uses exclusive instance resets in [step 13](#transfer) for setup and
   [cleanup](#cleanup). See [step 12](#twai-cleanup) for the TWAI cleanup reset
   fallback. Failed init unwinds leases once idle is proven.
   Shared parents remain enabled while any dependent is claimed. CPU/parent
   retuning returns `Busy` while any configured peripheral
   holds a rate lease; do not silently change SCL, bit rate or PWM.
5. Validate all arguments and reserve a completion slot before starting hardware.
   Each accepted finite operation has a generation and exactly one terminal
   result. An ISR records events; foreground drains them. No callback under a
   critical section. A notification means **drain until empty**. I2S returns its
   result directly under the [step 13 exit contract](#exits) without a completion slot.
6. A caller cannot reuse DMA descriptors/buffers until both peripheral and DMA
   are quiescent and its terminal result has been consumed. Descriptors and
   payloads initially reside in explicitly DMA-accessible internal SRAM; reject
   flash, PSRAM, TCM and overlapping RX/TX buffers. Do not infer DMA access from
   CPU readability or phase-2 cache mappings. AXI and AHB descriptor layouts
   and address widths are separately validated against their LL registers.
7. Stop reconciles latched completion/error events before deciding cancellation.
   DMA clients follow the request shutdown order in [step 3](#axi-lp-ahb-and-attachments-step-3).
   Prove idle and clear stale peripheral/DMA/CLIC pending state before releasing ownership.
   Timeout retains the lease and buffers in `fault` if idle cannot be proven.
   Recovery resets an exclusively owned block or an independently resettable
   direction, as in SPI DMA. Otherwise require system reset. TWAI bus-off recovery
   follows [step 12](#twai-entries). A new generation
   cannot inherit an old completion.
8. Transfers use a caller deadline and a finite iteration backstop. These bound
   failure handling even if the time source stalls. A completion observed after
   the deadline cannot establish an exact on-wire completion time. Report
   `Timeout` with unknown transfer outcome unless a documented event timestamp
   proves otherwise. Do not use ISR arrival order as a timestamp.
   This rule covers transfer completion; a bounded wait for a self-clearing
   handshake bit accepts the bit observed clear after the deadline.
   SPI DMA relaxes the reporting: see [its result contract](#result-contract).
   ADC one-shot accepts done on its final check ([step 11a](#adc-one-shot-step-11a)).
   ADC scan uses [step 11b](#adc-scan-step-11b) for bounds and result precedence.
   TWAI uses [step 12](#twai-budgets) for its transfer observation points.
9. Register fixes go in `patches/esp32_s31.zon`; never edit generated registers
   or vendor inputs. Compare offsets, access types, widths and reset values
   against IDF before enabling a peripheral namespace.

## Design tables

### Hardware inventory and integration

The implementation subset column is a deliberate scope limit, not a claim that
the silicon lacks the remaining features. All unlisted interrupts stay masked.

| Block | S31 inventory, features and interrupt sources | Initial implementation subset and layout difference |
| --- | --- | --- |
| I2C | Two HP controllers plus one LP controller; master/slave, 7/10-bit addressing, command sequences and FIFO. HP IRQs `I2C0/1`; completion, command end, ACK error, timeout, arbitration loss and FIFO events (TRM §§26.2–26.7; Caps:308–320; IRQ:42–43). | HP master, polled FIFO, 7-bit combined transactions. Add I2C1 without H2-only dispatch; bind command registers and update handshake to S31. LP and slave deferred. No GDMA attachment in this design (TRM §26.3 architecture). |
| SPI | GPSPI2/3; SPI2 up to eight data lines, SPI3 up to four, CPU buffer 16 words; 6/3 CS outputs. Transaction done and DMA FIFO errors, plus slave command events (SPI:31–70; `esp_hal_gpspi/esp32s31/spi_periph.c:15–69`). | Master single-line mode, CPU FIFO then DMA. Do not touch memory SPI used by flash/PSRAM. GPSPI names, source predividers and DMA FIFO/control fields get an S31 binding, not C3 address offsets (SPI:104–240,410–489). |
| LEDC | Two groups, each four timers/eight channels, 20-bit timer precision, fractional divider, gamma fade and overflow counting. `LEDC0/1` IRQs for duty-change end, overflow count and timer overflow (TRM §§30.2–30.6; LEDC:26–45; Caps:284–294; IRQ:50–51). | Static PWM and duty updates applied at the next overflow, without a wait; fades deferred. C6/H2 timer/duty arithmetic is reusable, but group/power/gamma layout is S31-specific; do not retain C3's narrower duty type (LEDC:317–340; TRM §§30.4.3–30.4.5). |
| RMT | One group, four TX plus four RX channels, 48 words/channel; carrier, filtering, RX ping-pong, TX loops and DMA. Shared `RMT` IRQ: TX/RX done, threshold/error, TX loop end (RMT:32–57; Caps:300–305; TRM §§32.2–32.4; IRQ:41). | Finite RAM TX/RX; whole-buffer done/error IRQs after polled bring-up. New channel count, event bit positions, RAM binding and clock/power setup. ISR refill and DMA only in the separately scoped extension below. |
| TIMG | Two groups with two 54-bit GPTimers each, alarm/reload, watchdog and clock calibration. Separate T0/T1 alarm IRQ per group (TIMG-group:20–23; TIMG:25–29; `esp_hal_timg/esp32s31/timer_periph.c:9–33`; TRM §§7.2–7.6). | Read/count/alarm with bounded snapshot; preserve watchdog boot policy. Add timer-1 register selection. No GPIO matrix or GDMA data attachment (TRM §§7.3–7.5). |
| GDMA | HP AHB: five TX/RX pairs; HP AXI: three; LP AHB: two. Independent directional IRQs for done/EOF, descriptor errors/empty and FIFO errors. AHB descriptor alignment 4 bytes; AXI 8 (GDMA:27–63; `esp_hal_dma/esp32s31/gdma_periph.c:9–74`). | Finite internal-SRAM chains and M2M on each bus; client attachment is a typed `(bus, trigger, direction)`, not old C3/C6 trigger numbers. AXI/AHB registers have separate backends (`esp_hal_dma/esp32s31/include/hal/axi_dma_ll.h:23–95`, `ahb_dma_ll.h:21–30`). No GPIO signals. |
| ADC | Two SARs, 16-entry pattern tables, single-ended/differential, scan/software/ETM trigger, filters/threshold monitors, DMA. Seven aggregated done/threshold/FIFO-overflow interrupts, routed as `LP_ADC` (TRM §§36.1–36.10; IRQ:163). Public IDF channels are eight/unit with 17-bit raw data; raw comparator vector differs from weighted code (Caps:150–169; ADC:202–215). | Bounded one-shot and internal calibration in [11a](#adc-one-shot-step-11a). [11b](#adc-scan-step-11b) adds bounded single-SAR scans into DMA SRAM and decodes their words with the same weights and fit. Pin mapping follows TRM §36.2.1 and IDF `esp_hal_ana_conv/esp32s31/adc_periph.c:10–22`; do not treat differential pairs as eight independent differential channels per SAR. |
| TWAI | Two TWAI-FD controllers, three mask filters and one range filter. Controller and timer IRQ per instance; TX result, RX-not-empty/full, arbitration loss, warning, bus error, overrun and fault-confinement events (Caps:384–387; IRQ:37–40; TWAI-FD:59–81). | Classical CAN only, polled with one TX buffer and the hardware RX FIFO. See [step 12](#twai-step-12) for timing, admission and recovery (TWAI-FD:657–808). |
| I2S | Two instances with separate TX/RX units. I2S0 supports PDM and RX recombination (TRM §§27.1–27.5). | [Step 13](#i2s-step-13) uses finite Philips stereo on either instance, with polling and a private HP AHB pair. |
| PCNT | Two instances, four units each, two channels/unit; threshold, limit, zero-cross and step notification; clear input, glitch filter. PCNT0/1 IRQs (PCNT:27–53; Caps:323–325; IRQ:133–134; TRM §§28.2–28.5). | Count/pause/clear/read and watchpoints; explicit group/unit/channel rather than C6 singleton registers. APB-clock filter arithmetic. No GDMA data attachment in the counter architecture (TRM §28.3). |
| MCPWM | Four groups, three timers/group, three capture channels on one capture timer/group; operators, comparators, dead time, carrier, sync and faults. PWM0–3 IRQs (MCPWM:34–43; IRQ:33–36; TRM §§31.2–31.4). | Basic PWM, forced idle stop, capture and fault latch; new group register map. Capture shares group clock on S31 (Caps:635). Carrier, dead time and ETM are deferred; no GDMA data attachment in this design (TRM §31.3). |

### Clock, reset, matrix and DMA bindings

All HP rows use guarded `HP_SYS_CLKRST` writes. ADC and LP DMA are explicit
exceptions, using `LP_PERI_CLKRST`; do not send them through an HP-only table.
The source sets below describe silicon; initial default is XTAL where listed,
fixed APB for PCNT, and bus clocks for DMA. RC_FAST/PLL/APLL/external selection
is rejected until its parent is explicitly enabled, measured/read back and leased.

| Block | Clock/reset and source binding | GPIO matrix IDs; DMA attachment |
| --- | --- | --- |
| I2C | `i2c0/1_ctrl0`: APB gate, reset pulse, function gate and fractional divider; XTAL/RC_FAST select 0/1 (I2C:152–191,231–235,847–869). | SCL/SDA 68/69 and 70/71; connect input and output for each open-drain pad (Matrix:148–155). No DMA used. |
| SPI | `gpspi2/3_ctrl0`: SYS/APB gates, reset, HS/MST gates, source and two predividers; BBPLL/RC_FAST/XTAL (SPI:104–240). | SPI2 clock/Q/D 53/54/55, HOLD/WP 56/57, IO4–7 58–61, CS0–5 62–67. SPI3 clock/Q/D 47/48/49, HOLD/WP 50/51, CS0/1/2 52/46/45 (Matrix:103–147). AXI triggers 1/2, separate RX/TX leases (DMA-map:28–29,60–61). |
| LEDC | Shared `ledc_ctrl0`, independent group APB/reset/function/source fields; XTAL/RC_FAST/PLL_DIV select 0/1/2; timer/channel power bits required (LEDC:161–193,291–294,317–372). | Group 0 outputs 126–133; group 1 230–237 (Matrix:263–277,467–481). No DMA used. |
| RMT | `rmt_ctrl0`: SYS/function gates, reset, integer/fractional divider; XTAL/RC_FAST/REF_F80M select 0/1/2. RAM power sequence before access (RMT:80–200). | TX outputs/RX inputs 246–249, directional IDs, not eight interchangeable channels (Matrix:496–503; RMT:32–35). AHB trigger 10 (DMA-map:20,53); RAM-only first. |
| TIMG | `timergrp0/1_ctrl0`: APB gate/group reset; separate T0/T1 gates and XTAL/REF_F80M/RC_FAST selections. Group reset re-enables flash-boot watchdog protection; disable that mode under the watchdog unlock protocol before returning (TIMG:104–158; TIMG-group:35–75). | No matrix signal or DMA used; retain SYSTIMER as deadline source (TRM §§7.3–7.5). |
| GDMA | `ahb_pdma_ctrl0` / `axi_pdma_ctrl0`: SYS gate/reset. LP uses `LP_PERI_CLKRST.ahb_dma_ctrl` gate/reset (GDMA:123–163). | No matrix. Keep AHB/AXI/LP trigger spaces distinct; memory-to-memory is a mode, not peripheral ID −1 written to hardware (DMA-map:10–66; `esp_hal_dma/esp32s31/include/hal/axi_dma_ll.h:26–27`). |
| ADC | `LP_PERI_CLKRST.adc_ctrl`: clock gate/reset, integer divider and XTAL/RC_FAST selection; `ADC.CTRL_DATE.CLK_EN` for register clock (ADC:123–147,535–568; TRM §36.2.2). Analog setup uses serialized REGI2C; never copy C6 attenuation writes (ADC:182–215). | Analog pads bypass the matrix. [Scan](#adc-scan-step-11b) uses LP AHB RX trigger 0 (DMA-map:34,65). |
| TWAI | `twai0/1_ctrl0`: APB/function gate, reset and XTAL/REF_F80M source (TWAI:42–45,144–202). | RX0/TX0 80/80; RX1/TX1 **81/83**, not a symmetric pair (Matrix:172–179). No GDMA used. |
| I2S | `i2s0/1_ctrl0` APB gate/reset and separate TX/RX core-clock banks, both using XTAL (TRM §§27.5.5–27.5.6). | TX BCK/WS/SD and RX BCK/WS/SD are 25/27/28 and 29/30/28 on I2S0, 31/33/34 and 35/36/34 on I2S1. Stream 0 uses HP AHB trigger 1 or 5 in each direction (Matrix:64–87, DMA-map:12–19,45–52). |
| PCNT | Shared `pcnt_ctrl0`, separate APB/reset fields, APB functional source; filter uses this rate (PCNT:53–70,502–518; TRM §28.4.2). | Group 0 pulse inputs 141–148, controls 149–156, clears 63–66; group 1 pulses 204–211, controls 72–79, clears 37–40 (Matrix:88–96,139–170,291–321,416–430). No DMA used. |
| MCPWM | `mcpwm0..3_ctrl0`: APB gate/reset, function gate, prescale and XTAL/RC_FAST/PLL_F160M source (MCPWM:120–222). | Group 0 outputs 89–94, sync 89–91, faults 92–94, capture 95–97; group 1 outputs 95–100, sync 98–100, faults 101–103, capture 104–106; group 2 outputs 86–88/110–112, sync 86–88, faults 110–112, capture 113–115; group 3 outputs 113–115/134–136, sync 119–121, faults 122–124, capture 125/134/135 (Matrix:184–282). No DMA used. |

The register audit must also retain these S31 details: I2C has eight command
words, with RESTART/WRITE/READ/STOP/END opcodes 6/1/3/2/4 and a configuration
update operation (I2C:30–58,138–141). RMT LL indexes TX and RX independently
from 0 to 3; translate RX logical indices into their separate RAM/register
bank rather than extending the old two-channel arithmetic (RMT:8,32–47;
TRM §§32.3.2–32.3.3). TWAI RAM must be taken out of low-power mode through
`HP_SYSTEM.sys_can0/1_mem_lp_ctrl`, independently of its clock gate
(TWAI:61–72). ADC must enable its reference generator before conversion:
IDF uses precharge, power-up and settle delays of 2 µs, 600 µs and 2 µs,
skipping the sequence only if already idle-on (ADC:577–614). Preserve those
minimum waits with a free-running timer; a tick-rounded sleep may be too short.
Do not assume a clock/reset readback alone proves any of these RAM/analog
blocks operational.

### Phases (applied independently to each handle using the common contract)

These tables define a common contract with peripheral bindings below; they are not a proposal for a generic
runtime driver framework. Even a polled peripheral has a hardware-owned phase.
GDMA uses one machine per bus/channel/direction. LEDC, PCNT and MCPWM keep
timer, channel and unit admission state in their group owner.
ADC uses the controller phases and admission in [step 11a](#adc-one-shot-step-11a).
I2S follows its local [exit table](#exits) for transitions and ownership.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| off | No driver ownership | boot, deinit | init → ready | foreground |
| ready | Claimed, configured, requests stopped | init, consumed terminal result | submit/start → active; deinit → off | foreground |
| active | Transaction, sampling, counting or waveform progressing | start | completion → draining; error/cancel → stopping | ISR or foreground reconciliation |
| draining | Terminal boundary reached; peripheral/DMA may still own data | completion | idle proof and terminal publication → ready | ISR records; foreground finalizes |
| stopping | Ownership retained while quiescing; DMA request shutdown follows [step 3](#axi-lp-ahb-and-attachments-step-3) | cancel, deadline, error | idle proof → ready with result; failed idle proof → fault | foreground, ISR records late events |
| fault | Ownership retained; no new work | failed quiescence | exclusive recover → ready; otherwise system reset | foreground |

`ready` after a transaction is not admission permission until its reserved
terminal slot is drained. Completion handling may finalize draining/stopping
inside a bounded ISR if no wait/copy is required; otherwise `poll` finalizes it.

### Ownership

| Mutable field/resource | Writer | Reader | Guard and lifetime |
| --- | --- | --- | --- |
| `phase`, generation, pending result, progress, error latch | foreground and ISR | both | Core-0 mask, reconcile before transition; never clear error when merely requesting stop |
| requested configuration | foreground in ready | foreground | Immutable while active; distinct from applied configuration |
| applied configuration, parent-rate lease, group/child claim bits | foreground | foreground/ISR | Core-0 mask and shared-register guard; release only after last child stops |
| callback routing pointer | foreground init/deinit | ISR | Stationary caller handle; install before unmask, remove after idle and pending clear; reject second owner |
| DMA payload and used descriptors | caller before start, then driver and DMA | driver and DMA, then caller | Peripheral clients retain the caller's loan through the [joined idle proof](#axi-lp-ahb-and-attachments-step-3) and terminal consumption. See the [ADC fault rule](#adc-scan-step-11b) and [I2S exits](#exits) for retained loans. |
| descriptor status/owner bits | CPU before publication, DMA while running | opposite side after ownership handoff | Bus-specific layout, I/O fence before start and after observed completion; no atomic RAM operations on MMIO |
| completion slot and bounded RX queue | ISR or foreground reconciler | foreground | Masked updates; reserve one terminal slot per accepted TX/finite operation; RX overflow is explicit and sticky |
| ADC weights and voltage coefficients | `init` | foreground read and scan decode | ADC instance lease, immutable until teardown |
| ADC scan RX channel and drain storage | `scan`, `deinit`, DMA | `scan`, `deinit` | Stationary channel and attachment held through RX teardown. Scratch storage stays with the driver through cleanup ([11b](#adc-scan-step-11b)). |
| counter accumulator/capture samples/watchpoints | ISR and foreground | foreground | Mask snapshot; distinguish requested clear from applied clear; overflow never silently wraps a software total |

### Events × phases

Each enabled event maps to a row here through the next table. `ack` means capture
status/data first, then exact W1C or the documented FIFO-drain acknowledgement;
it never means clearing an event needed by another direction/channel. PCNT and
MCPWM capture acknowledge their own event first and read the data after it, with
a second look at the flag where a mix matters (steps [10a](#pcnt-step-10a) and
[10b](#mcpwm-step-10b)).

| Event class | off | ready | active | draining | stopping | fault | Clear/ordering rule |
| --- | --- | --- | --- | --- | --- | --- | --- |
| progress / RX data / watchpoint | masked | discard stale, diagnose | record/drain bounded batch | record preceding terminal | reconcile before stop result | diagnostic only | Ack after capture; bounded batch leaves remaining FIFO work pending |
| terminal success | masked | stale, cannot complete next generation | record, enter draining | merge same generation, no second terminal | On cancellation, success wins if its boundary already latched. ADC scan uses the GDMA deadline decision and the [step 11b](#adc-scan-step-11b) result order | retain diagnostic | Clear stale before start; ack after status/ownership capture |
| hardware error / overflow / underrun | masked | diagnose; prevent start until clean | latch error, enter stopping | error wins over apparent success for affected data | retain first failure, continue stop; ADC scan latches overflow until the SARs are idle and uses the [step 11b](#adc-scan-step-11b) result order | retain diagnostic | Ack captured bits; error result includes validity/partial length |
| completion/error latched while masked | masked | reconcile before submit/configure | same processing before cancel/retune | reconcile before release | reconcile before publishing stop | no new admission | Snapshot peripheral and DMA state under mask; process errors and completed boundaries before transition |
| caller deadline | no wait | no wait | enter stopping; completion time unknown unless timestamp proves it | finish if ownership proven, else stopping | bounded retry then fault | no automatic retry | Never clear only after waiting; timeout is a software policy, not a hardware event. An ADC scan EOF first seen by GDMA with the capture budget expired stays a timeout |
| stale IRQ from previous generation | masked | ack without result | impossible after correct teardown; fault if provenance ambiguous | same | absorb before releasing old generation | diagnostic | Disable/idle/clear both controllers before next generation |

### Entry points × phases

All hardware entries guard core 0 first. The proposed public hardware surface is
listed below; aliases exposed for existing consumers obey the same admission
row, including `apply`, `transfer`, `read`, `write` and adapter vtables.
A blocking convenience operation internally drives the same machine and cannot
bypass admission. Calling a blocking operation from ISR returns `Busy`.

| Entry family | off | ready | active | draining | stopping | fault |
| --- | --- | --- | --- | --- | --- | --- |
| init/claim | run | Busy | Busy | Busy | Busy | Busy |
| configure, clock/pin/source setters | Unavailable | run if no unread terminal and no active sibling affected | Busy | Busy | Busy | Failed |
| submit/start/transaction | Unavailable | run after reservation/validation | Busy | Busy | Busy | Failed |
| poll/status/read-events | Unavailable | run | run | run, finalize if idle | run, finalize if idle | run diagnostics |
| snapshot/read-counter | Unavailable | run | run bounded snapshot | run | Busy | Failed |
| cancel/stop | Unavailable | run, no new terminal | run → stopping after reconcile | run, reconcile success first | run idempotently | Failed, ownership retained |
| deinit/release | run idempotently | run after terminal drain and idle proof | Busy | Busy | Busy | Failed |
| recover/reset | Unavailable | run only exclusive/no unread result | Busy | Busy | Busy | run if exclusive; otherwise Failed |
| internal ISR dispatch | park route, diagnose without peripheral MMIO | ack stale | reconcile bounded work | record/finalize without waits | record/finalize without waits | mask source, diagnostic |

Handles using the common entry families have `claim`, `configure`, `poll`,
`status`, `stop`, `recover` and `deinit`. LEDC, PCNT and MCPWM operations have no
completion, and ADC reads and scans return their results directly. Steps [9](#ledc-step-9),
[10a](#pcnt-step-10a), [10b](#mcpwm-step-10b), [11a](#adc-one-shot-step-11a)
and [11b](#adc-scan-step-11b) define those entry points and admission.
[TWAI step 12](#twai-step-12) defines its own tables. I2S follows its local
[admission](#entry-and-admission), [poll](#transfer) and [exit table](#exits).
For handles using the common
contract, `claim` initializes caller-provided stationary storage in place,
before publishing an ISR routing pointer; it does not return a movable owner.
`poll` consumes queued events; `status` snapshots without consuming them.
`recover` uses the exclusive reset rule; `deinit` never implicitly cancels.
These methods and all additional hardware methods below guard core 0 first.

| Module / S31 handle | Additional hardware entry points | Admission family |
| --- | --- | --- |
| I2C `Bus` | `transaction`, existing blocking/vectored aliases | submit; the blocking wrapper drives poll/stop to completion |
| SPI `Bus` | `transfer`, `transfer_dma` | submit |
| LEDC `Group` | `configure_timer`, `start`, `set_duty`, `stop`, with timer or channel selector | see [LEDC](#ledc-step-9): no terminal result, so no `poll`, `status` or `recover` |
| RMT `Group`, `Tx`, `Rx` | Group `init`; channel `start` on a previously claimed stationary handle | init; start; group reset requires no channel owner |
| TIMG `Group` | `start`, `read`, `set_alarm`, with timer selector | start; read = snapshot; set_alarm = configure |
| GDMA `Channel` | `attach`, `start`, with bus/channel/direction fixed by claim | attach = configure; start; M2M claims both directions first |
| ADC `Controller` | `init`, `read(unit, channel)`, `scan`, `decode_scan_word`, `deinit` | [Step 11a](#adc-one-shot-step-11a) owns admission. |
| TWAI `Instance(n).Controller` | `init`, `start_transmit`, `poll_transmit`, `wait_transmit`, `transmit`, `abort_transmit`, `receive`, `clear_receive`, `error_counters`, `recover`, `stop`, `deinit` | [Step 12](#twai-step-12) owns admission. Init joins in the selected mode. One TX result may be outstanding. |
| I2S `Instance(n).Port(channel)`, with `Port(channel)` aliasing I2S0 | `init`, `transfer`, `deinit` | [Admission](#entry-and-admission) and [exits](#exits). |
| PCNT `Group` | `configure`, `start`, `stop`, `clear`, `count`, `take_event`, with unit selector | see [PCNT](#pcnt-step-10a): no terminal result, so no `poll`, `status` or `recover` |
| MCPWM `Group` | `configure`, `start`, `set_duty`, `stop`, `faulted`, `clear_fault`, `configure_capture`, `read_capture`, with unit or channel selector | see [MCPWM](#mcpwm-step-10b): no terminal result, so no `poll`, `status` or `recover` |

Child timer/unit/channel resources are selected explicitly and cannot reset or
release a live sibling. Low-level `connect_pins`, clock-source setters,
`set_interrupt_enabled`, `clear_interrupt` and hardware readback accessors
must either be private or cross the same guarded owner boundary. A pure
interrupt-source encoding accessor may remain unguarded. Applications do not
change interrupt masks behind a claimed driver's reconciliation logic.

### Binding each driver to the tables

This table defines which event classes exist and which entry families are
present. Everything else stays masked/unsupported, so there are no implied
unhandled events. Polled paths call the same reconciliation logic as an ISR.
Hardware sources/semantics are those cited in the inventory and binding tables.

| Driver | Active/draining meaning and enabled events | Entry families and additional restriction |
| --- | --- | --- |
| I2C | Active command sequence; command-end/FIFO progress, transaction-complete terminal, ACK/arbitration/timeout errors. Draining includes STOP/bus-idle proof. | init, configure, transaction, poll, stop, release, recover. A FIFO chunk is not transaction completion; repeated START stays active. Reset cannot imply a wedged external bus recovered (TRM §§26.4.6–26.4.15,26.7). |
| SPI CPU/DMA | Active shift; transaction-done plus RX/TX DMA EOF/descriptor status; FIFO/descriptor errors stop. Draining waits for shift end **and both DMA directions**. | All except snapshot. Arm RX before starting shift, publish TX before triggering; in-place duplex requires a future reviewed bounce-buffer path (SPI:410–489; DMA-map:28–29,60–61). |
| LEDC | Active PWM; no IRQ and no terminal event. Hardware applies a duty change at the next timer overflow; software does not wait for it. Stop puts the pad at its idle level at once. A fade extension would add a duty-end terminal and a separate active fade operation. | init, configure-timer, start, set-duty, stop, deinit. Duty changes while active; a timer cannot be retuned while an active channel uses it ([step 9](#ledc-step-9); TRM §§30.4.3–30.4.5). |
| RMT RAM/IRQ/DMA | Active TX/RX, done terminal, channel error failure; RX full without END/ERR stays active and is reported failed only at reception end. Initial IRQ mode masks threshold/loop events. DMA extension joins peripheral done with DMA ownership return; DMA EOF alone is not line idle. | All except snapshot; stop RX freezes length before publication; TX draining holds the pin low for the protocol reset policy before next start (TRM §§32.3–32.4; RMT:41–49,256,561). |
| TIMG | Active counter/alarm; alarm is progress for periodic mode or terminal for one-shot. Snapshot-valid is a bounded poll, not a public completion. | All families; count reads are non-destructive. Alarm target/reload changes require stopped state, no implicit shared-group reset (TRM §§7.4.2–7.4.4,7.6). |
| GDMA | Active descriptor walk; done/OUT EOF are progress, successful RX EOF/TX total completion terminal as required by the selected LL; descriptor/FIFO/empty errors stop. Draining requires link idle and ownership return. | All except snapshot. Finite chains only; never relink a hardware-owned descriptor; independent IN/OUT sources (GDMA:27–38; `esp_hal_dma/esp32s31/gdma_periph.c:9–74`). |
| ADC | Polled SAR done in [11a](#adc-one-shot-step-11a), RX status and sticky FIFO overflow in [11b](#adc-scan-step-11b). IRQs stay masked. | The ADC phase table governs entry to and exit from fault. |
| TWAI | Polls the selected TX buffer, RX FIFO and fault state. Controller and timer IRQ delivery stay disabled. | [Step 12](#twai-entries). RX stays independent while running. `clear_receive()` writes one command and reads back RX status. A live TX or unread result blocks another submit, stop and bus-off recovery. |
| I2S | [Step 13 poll](#transfer) judges each direction and joins successes. IRQ delivery stays disabled. | [Step 13 exits](#exits). |
| PCNT | Counting; no IRQ and no terminal event. Limits, thresholds and zero are latched for a poll. | See [PCNT](#pcnt-step-10a); a changed configuration needs a stopped unit. |
| MCPWM | Waveform and capture; no IRQ and no terminal event. A fault holds the outputs idle in hardware and is latched for a poll. | See [MCPWM](#mcpwm-step-10b). Duties change while active; `clear_fault` leaves the unit stopped, so it never resumes after a fault by itself (TRM §§31.3–31.4). |

### Timing budget

The following are admission formulas or explicit software policies. None is a
measured S31 interrupt latency. Host tests must exercise zero, maximum,
overflowing and just-unrepresentable arguments; board tests report actual rates
against SYSTIMER. No numeric rate is accepted just because a divider fits.

| Driver / quantity | Bound or policy | Source and use |
| --- | --- | --- |
| Caller-timed operations | Nonzero caller deadline plus iteration backstop; self-test uses a separate outer watchdog budget. Reject unrepresentable absolute deadlines. | Design policy; SYSTIMER bounded-read contract in [shared registers](esp-shared-registers.md). No masked wait, except the bounded REGI2C transaction of [step 11a](#adc-one-shot-step-11a). LEDC, PCNT and MCPWM stop with register writes and no wait, and reset through the lease readback, so none takes a deadline. |
| I2C SCL and timeout | Derive low/high/setup/hold/filter/stretch values from selected source; reject rates not expressible in S31 fields. Timeout bounds the entire repeated-START transaction. | TRM §§26.4.3–26.4.9; I2C:189–235. Host `s31_i2c_timing_boundaries`. |
| SPI shift / DMA | Compute bits/rate plus CS setup/hold for requested transaction; outer deadline may be longer but not used as a physical completion timestamp. CPU chunk ≤64 bytes. | SPI:41–47; `esp_hal_gpspi/esp32s31/spi_periph.c:15–69`. Host `s31_spi_dividers_and_lengths`. |
| LEDC | Frequency = source / divider / counter period; validate 20-bit resolution and fractional divider before programming, reject duty outside selected period. | TRM §§30.4.3–30.4.4; LEDC:36–37. Host `s31_ledc_period_duty_boundaries`. |
| RMT | 15-bit pulse durations; full one-LED frame is 24 items plus reset/terminator, within one 48-word block. Initial mode needs no refill latency guarantee. RX full is reported at idle END, not at fill; continuous input requires a caller stop/deadline. | TRM §§32.3.2–32.3.4; Caps:300. Host `s31_rmt_pack_and_capacity`. |
| RMT refill extension | Worst IRQ latency + encoding + RAM writes must be less than the remaining half-buffer wire time at the fastest admitted symbol rate. If unmeasured, reject refill mode. | TRM §§32.3.3–32.4; design admission rule. Record measured margin before enabling this extension. |
| TIMG | Counter width 54, prescaler width 16; validate reload/target and counter wrap with checked arithmetic; bounded snapshot. | TRM §§7.4.1–7.4.4. Host `s31_timg_wrap_and_snapshot_timeout`. |
| GDMA | Check each bus's descriptor alignment/length/address encoding and total transfer length; never truncate pointer bits. Completion requires peripheral drain as well. | GDMA:57–63; bus-specific LLs cited above. Host `s31_dma_descriptor_boundaries_and_bus_routes`. |
| ADC one-shot / scan | See the driver-specific bounds. | [One-shot conversion](#adc-one-shot-step-11a) and [scan drain, capture and shutdown](#adc-scan-step-11b). |
| TWAI | Exact nominal rate from leased XTAL, bounded waits and a caller RX service budget. | [Step 12 quantities](#twai-quantities). |
| I2S | Observation deadline and independent cleanup bounds. | [Minimum timeout](#i2s-quantities), [cleanup](#cleanup) and [exits](#exits). |
| PCNT | The counter returns to zero at a limit and the latch holds only the latest event, so a limit crossing can go unseen between polls. Only the finite hardware count is exposed, with no extended total. | TRM §§28.4–28.5. Host `s31_pcnt_limit_and_filter_boundaries`. |
| MCPWM | Validate timer period, divider and duty; capture differences wrap; fault-to-output latency has no measured board bound here. No safety-rated motor protection claim. | TRM §31.3; MCPWM:181–222; Caps:635. Host `s31_mcpwm_period_duty_boundaries`. |

### Spec rules

These rules apply to each instantiated machine above. The phase introduces no
new portable interface and no protocol parser for formats outside its subset.

| Rule / source | Enforced contract | Planned host test |
| --- | --- | --- |
| I2C command protocol, TRM §§26.4.10–26.4.15,26.6.7 | Combined write/read uses repeated START; last received byte is NACKed, then STOP; no ACK loss reported as success. | `s31_i2c_combined_nack_stop` |
| SPI mode and length, SPI:31–47,654–680 | Accept modes 0–3 with correct sampling/launch edges; finite duplex lengths/bit counts validated; reject unsupported lanes/slave mode. | `s31_spi_modes_and_invalid_lengths` |
| LEDC, TRM §§30.4.3.3–30.4.4 | Duty/period consistency, and all channels sharing a timer protected from retuning. | `s31_ledc_shared_timer_busy` |
| RMT, TRM §§32.3.2–32.3.4 | Duration zero terminates; GRB bytes encoded MSB-first; capacity checked before writes. | Existing `rmt.zig` encoding test, plus `s31_rmt_terminator_and_done` |
| TIMG, TRM §§7.4.2–7.4.4 | Snapshot coherence; one-shot versus reload alarm semantics; preserve sibling/watchdog state. | `s31_timg_alarm_and_sibling_reset` |
| GDMA bus contract, GDMA:27–63; DMA-map:10–66 | Correct bus/trigger/direction; descriptor ownership and exact terminal result; no reuse after failed stop. | `s31_dma_latched_eof_cancel_and_failed_stop` |
| ADC, TRM §§36.3–36.8; ADC:202–215 | Fold the 17 raw bits before voltage fitting. See the [ordered scan result](#adc-scan-step-11b). | `s31_adc_weight_fold` and the scan admission, packing and word tests in `adc/s31.zig` |
| I2S format and end conditions, TRM §§3.6,27.5.1–27.5.5,27.7–27.8 | Whole Philips stereo frames, exact DMA completion and TX wire-end counts. | [Step 13 exits](#exits). |
| PCNT, TRM §§28.4–28.5 | Signed count, edge and control actions, threshold order and filter range checked. | `s31_pcnt_edge_control_and_watchpoints` |
| MCPWM, TRM §31.3 | Duty at most the period, outputs held idle on a fault, explicit restart after `clear_fault`. | Board check `mcpwm_capture_fault`; host `s31_mcpwm_force_brake_words` |
| Shared lifecycle, this design | For every driver: completion/error while masked before cancel/reconfigure; stale event before restart; double claim; queue full; core-1 entry before metadata access. | `s31_peripheral_transition_matrix`, primary-guard panic harness per entry family |

### Board LED and RMT path

The schematic identifies **WS2812B-1010**, data on **GPIO60** through R11 and
Q1, with R9 pulling the LED-side data node to 5 V and Q1's gate tied to ESP_3V3
through R10 (Waveshare schematic page 1, RGB LED detail). Reuse board
`rgb_data`; this is an addressable LED, not a GPIO-toggle LED. Keep unrelated
USB/BOOT/flash pins untouched and restore GPIO60 routing at teardown.

Choose RMT TX0 output 246, route it to GPIO60, configure idle low, power RAM,
write the complete frame and reset symbols, then terminator before starting
(Matrix:496–497; RMT:80–200; TRM §§32.3.2–32.3.4). Reuse `Item` and
`encode_ws2812`; send GRB bytes, MSB first. The IDF reference encoder uses
0.3/0.9 µs for zero and 0.9/0.3 µs for one, with a 50 µs reset
(`examples/peripherals/rmt/led_strip/main/led_strip_encoder.c:86–112`, relative
to the IDF root). At the board's 40 MHz XTAL, use integer tick counts 12/36
and 36/12, with no fractional RMT divider (board crystal: schematic page 1;
RMT source/divider: RMT:172–200). Use a **300 µs reset-low policy** as extra
margin, not as a claimed LED minimum. It fits in a pulse field at this rate
(TRM §32.3.2). The exact LED variant's tolerance remains an open question.

Initial one-LED transfer uses neither DMA nor threshold refill; TX-done/error
can be polled, then enabled as an IRQ using the same state machine. RMT RX0
on input 246 can observe GPIO60's MCU-side pad while TX0 drives it
(Matrix:496–497; GPIO bidirectional setup follows the existing S31 GPIO HAL).
This checks MCU-side pulse durations; it cannot measure Q1's 5 V waveform or
prove light emission. Human observation of red/green/blue/off is separate evidence.

### PR-sized implementation order

Every row has fixed scope, updates this document for deliberate changes, and
adds its named host/board checks. Do not combine later clients to hide plumbing
failures. Nothing in this list authorizes implementation before design review.

| Step | Fixed scope / dependency | Completion boundary |
| --- | --- | --- |
| 1 | S31 clock/reset gate entries, parent-rate leases, typed matrix constants, guard coverage and required register patches only | Readback and sibling-preservation host/board tests; existing selftest remains intact. Most later drivers depend on this. |
| 2 | GDMA HP AHB backend, finite SRAM descriptors/M2M, channel leases/IRQs and stop/fault lifecycle | M2M, descriptor-boundary, stale-event/cancel and failed-stop tests. No peripheral client. |
| 3 | GDMA AXI and LP AHB backends and typed attachment map | Same finite-chain suite per bus, wrong-bus rejection; no PSRAM or cyclic chains. Provides AXI for SPI and LP AHB for ADC. |
| 4 | TIMG counters/one-shot alarms and watchdog-safe group reset | Snapshot/alarm/readback tests on all four timers; no RTOS tick migration. |
| 5 | RMT RAM TX/RX, whole-buffer IRQ completion and GPIO60 LED selftest | Pulse loopback and board LED sequence; no refill/DMA. |
| 6 | I2C HP0/1 master plus existing portable adapters | NACK/timeout/internal checks; combined transaction host suite; no slave/LP support. |
| 7 | SPI2/3 master FIFO plus `SPI_Device` adapter | Mode/length/pad-loopback tests; no DMA yet. |
| 8 | SPI finite AXI-DMA transfers | Paired-direction stop, FIFO/DMA boundary and loopback tests; no slave or PSRAM. |
| 9 | LEDC static PWM/duty updates on both groups | Counter/edge loopback and group isolation; no fade API. |
| 10a | PCNT groups/count/pause/watchpoints | GPIO edge, control, filter and limit tests on both groups; no interrupt. |
| 10b | MCPWM basic PWM/capture/fault | Capture and forced-safe-output tests; no advanced waveform modes. |
| 11a | ADC one-shot/internal weight calibration | Internal-reference calibration, result decoding and cleanup tests; no external accuracy claim. |
| 11b | [ADC finite LP-DMA scans](#adc-scan-step-11b) | Check both SARs, exact EOF and tags, decode parity on GPIO54, cadence, descriptor boundaries and SRAM guards. Exercise pattern aliasing, RX timeout, delayed-stop overflow and fresh, exact-length restarts after each dirty exit using distinct tags and input levels. |
| 12 | TWAI classical CAN, polled TX/RX, abort and bus-off recovery | Same-pad loopback and cleanup on both instances. A terminated bus checks ACK, arbitration, recovery and the 1 Mbit/s polling budget. |
| 13 | [I2S finite Philips stereo HP AHB GDMA](#i2s-step-13) | Exact frame counts and one ordered stop/reset procedure. |
| 14 | Optional RMT DMA and interrupt-refill extension | Separate latency review and measured admission bound; no implicit acceptance merely because the LED works. |

## Prior art

- Existing C3 drivers use the legacy system register path; C6/H2 drivers use
  PCR-based paths in `system/`, `rmt/`, `timer/` and `ledc/`. Reuse their pure
  argument validation and transfer semantics. S31 gate/reset bindings come
  from the IDF rows above, rather than a capability test that also matches P4.
- [P4 bring-up](esp32-p4.md) and `clocks/esp32_p4.zig` provide the sibling
  HP_SYS_CLKRST and readback pattern; `clocks/hp_sys_clkrst.zig` is already shared.
  **Main does not expose working P4 I2C/SPI/GDMA/I2S/RMT/TIMG/ADC/TWAI/LEDC
  namespaces**: `hal.zig` still sends these CLIC targets to `clic_unported`.
  Do not describe P4 peripheral implementations as reusable completed drivers.
  `sdmmc.zig`, `emac.zig`, `cache_p4.zig` and the
  [P4 SD](esp32-p4-sd-card.md)/[Ethernet](esp32-p4-ethernet.md) designs are
  prior art for descriptor lifetime and failed quiescence, not S31 DMA register
  or cache-alias authority. Initial internal-SRAM-only DMA avoids importing
  their P4 external-memory/cache contract.
- [ESP shared registers](esp-shared-registers.md) supplies exact masked updates,
  reset-pulse atomicity and bounded snapshot/error patterns. Apply it to the
  shared LEDC/PCNT clock words as well as each per-module word; independently
  configured groups cannot overwrite each other's gate state.
- IDF v6.1.1 target LLs and `esp_hal_*/esp32s31/*_periph.c` provide instance,
  signal and IRQ bindings. The `esp_driver_*` implementations provide sequencing
  prior art: `esp_driver_i2c/i2c_master.c`,
  `esp_driver_spi/src/gpspi/spi_master.c`, `esp_driver_ledc/src/ledc.c`,
  `esp_driver_rmt/src/rmt_tx.c`, `esp_driver_gptimer/src/gptimer.c`,
  `esp_driver_twai/esp_twai_onchip.c`, `esp_driver_i2s/i2s_common.c`,
  `esp_driver_pcnt/src/pulse_cnt.c`, `esp_driver_mcpwm/src/mcpwm_cap.c`.
  Use their stop-before-release and shared clock ownership concepts; do not
  copy heap allocation, FreeRTOS queues or unbounded LL waits. GDMA lives in
  `esp_driver_dma/src/` and `esp_hal_dma/`; ADC lives in `esp_adc/` and `esp_hal_ana_conv/`, rather
  than invented `esp_driver_gdma`/`esp_driver_adc` components.
- `esp_hal_ana_conv/adc_hal_sw_weight.c:49–59,99–150`
  provides internal calibration sequencing; replace its unbounded sample wait
  and global scratch with deadline-bound operations on a claimed handle.

## Shared patterns

Use [CLIC routing](esp-clic.md) for source/line allocation,
[multicore](esp32-s31-multicore.md) for primary guards and doorbells,
[shared registers](esp-shared-registers.md) for short masked updates,
[interrupt ownership](interrupts.md) for stationary ISR contexts, and
[base interfaces](base-interfaces.md) for portable adapter semantics.
The [P4 design](esp32-p4.md) is a comparison, not an S31 capability switch.

## Clock plumbing API (step 1)

`clocks.PeripheralLease.claim` initializes stationary caller storage. Multiple
owners of one gate share its enable bits; only the last release restores bits
opened by the first owner. Reset is separate and returns `Busy` with another
owner. The lease records XTAL, SYS or APB readback and blocks CPU/tree changes
until release. Unsupported RC_FAST/PLL/APLL peripheral sources remain unavailable.
I2S instance leases cover APB/reset. The [step-13 port](#i2s-step-13) owns
TX/RX functional clocks and dividers for each transfer. TIMG reset clears restored
flash-boot watchdog mode before returning. No timer driver is enabled here.

The existing raw `Module` API remains limited to startup SYSTIMER/UART gates;
new peripherals use leases. A lease's caller proves idle before `deinit`.
`check_peripheral_gates` runs only in primary `main`, before secondary launch.
The optional `-Ds31_peripheral_guard_fault=true` scenario calls
`PeripheralLease.readback` from the secondary core with invalid storage. Its
primary guard must fault and park before inspecting that storage, and core 0 must
observe the published `primary_handler_wrong_core` fault record.

Register fields used by step 1 already exist in the vendor SVD, so it needs no
new register patch. The existing AHB channel-number patch is retained.

## HP AHB GDMA API (step 2)

`gdma.Channel(.ahb, index, direction)` fixes the bus, channel and direction
in its type; `claim` initializes stationary caller storage and optionally
reserves a core-0 CLIC slot. The caller installs that type's `interrupt_handler`
in the slot. TIMG, RMT and GDMA share the core-0 route admission check. A
supplied slot of 0 or 6 returns `InvalidInterrupt`. A slot that is enabled
or already has a matrix source, or a peripheral source already mapped to
any slot, returns `Busy` before any peripheral or matrix change. A claim
without a slot leaves the matrix alone. GDMA copy checks both directional
routes before claiming either channel. Teardown restores the priority of
a slot claimed by the driver and leaves it disabled and unmapped. Pure
`source()` only encodes the directional interrupt identity.

`gdma.Copy(.ahb, index)` owns both directional channels and one of the two
M2M-free dummy selectors (9 or 15), per `ahb_dma_ll.h:25`. Memory-to-memory
is enabled through RX `MEM_TRANS_EN`, never by writing the M2M trigger's −1.
There are at most two simultaneous HP AHB copies despite five channel pairs.
`start` validates four disjoint SRAM regions before writing descriptors,
reserves both results, publishes RX then TX, and returns a generation.
Descriptor filling and foreground ownership scans run outside the core mask.
The ISR records register events only, with exact W1C masks and no callback.

`status` drives reconciliation without consuming results; `poll` consumes the
single compound completion only after both directions are quiescent. Successful
completion includes `valid_bytes`; failures leave it null (unknown validity and
partial length), including an EOF first observed after the caller deadline.
Hardware and descriptor errors win over apparent success. `stop` reconciles
latched status before cancellation and uses its caller deadline and iteration
limit. Every accepted transfer also has a finite poll backstop for automatic
error/timeout stopping, including a stalled SYSTIMER.

A stop **does not reclaim a descriptor whose owner bit remains set**, even if
LINK.PARK is asserted. It retains both descriptors and buffers in `fault`.
This conservative choice follows the reviewed ownership-return requirement;
it does not assume that IDF's stop strobe returns an unfinished descriptor.
`recover` resets only an exclusively owned bus, clears both DMA/CLIC pending
states and preserves the original generation's terminal reservation. A copy
moves an already-quiescent peer result into its compound reservation before
that reset, so no directional unread result is overwritten. Recovery must be
explicit; a failed stop is never reported as successful cancellation.

Only Copy configures M2M selectors. Step 3 adds peripheral `attach` and the
other buses below. No peripheral client or external-memory DMA is enabled.
The AHB registers used here match the IDF offsets, widths and reset values;
the existing channel-number patch is sufficient. RX/TX error masks also
include the generated AHB response-error fields. All other events are masked.

The additive `gdma_ahb_m2m` check verifies byte tails, descriptor boundaries,
SRAM guards, both directional IRQ routes, latched EOF before stop,
cancellation/recovery, restart and terminal uniqueness. The separate
`-Ds31_dma_guard_fault=true` image deliberately calls `Channel.status` from
core 1 with invalid storage. Its guard must fault before metadata access.
That is the only DMA call from core 1. Normal DMA checks run in primary `main`,
before secondary launch.

## AXI, LP AHB and attachments (step 3)

The same directional and paired state machines now run on `.axi` and
`.lp_ahb`. Each bus has its own channel, trigger and gate ownership; CPU IRQ
slots remain shared across buses. AXI binds LINK1/LINK2 and its separate
IN/OUT banks, while LP binds the LP-prefixed AHB registers and LP clock/reset
gate. All link addresses are full 32-bit values, validated before narrowing.
Comptime checks cover link/control and raw-status offsets and link-address
width on every channel, including channels not used by the board tests.
The vendor registers plus the existing HP AHB channel-number patch suffice;
no generated register file or vendor input changes.

`gdma.descriptor_type(bus)` selects the 12-byte, 4-byte-aligned AHB layout
or the 16-byte, 8-byte-aligned AXI layout. `gdma.Descriptor` remains the AHB
alias. Both payloads and descriptors must fit entirely in DMA SRAM
`0x2f000000..0x2f080000`; LP SRAM, TCM, flash and all PSRAM aliases remain
rejected. Bus-specific M2M-free masks are HP AHB `0x8200`, AXI `0xffc0`,
LP AHB `0xfffc` (IDF `ahb_dma_ll.h:25,29`, `axi_dma_ll.h:27`). AXI uses
all three FIFO levels' generated error flags, leaving link-switch events
masked. AHB includes its response-error flags. No cyclic links are built.

`Channel.attach(.{ .trigger = ..., .direction = ... })` validates the bus
and direction before MMIO and reserves that bus's directional trigger.
It replaces an old binding only in ready with no unread result and proven
DMA idle. A busy target preserves the previous binding. The map covers the
clients named by this design: RMT and eight I2S selectors on HP AHB, SPI2/3
on AXI, and receive-only ADC on LP AHB. [Step 13](#i2s-step-13) uses only
I2S stream 0 of each instance. Other silicon clients are deliberately
unavailable. M2M is a separate mode and cannot be selected through this map.

A directional DMA terminal proves DMA idle and descriptor ownership return. For
ADC RX, a channel reset at PARK stands in for the return
([step 11b](#adc-scan-step-11b)).
The peripheral client disables requests before an explicit DMA stop. A channel
that sees a DMA error or its deadline stops itself; ADC scan then disables its
requests at once, and SPI DMA as [step 8](#phases-and-service) describes.
I2S resets the controller first and stops its private pair last ([cleanup](#cleanup)).
The client retains the outer loan and
joins the DMA terminal with peripheral idle before returning the result or reusing
buffers and descriptors. Copy joins its two memory directions internally.

Entry admission precedes deadline creation and argument validation, so an
unclaimed handle returns `Unavailable` without reading SYSTIMER and an active
handle returns `Busy` without touching descriptors. Register-event decoding
is host-tested separately from the state machine, including OUT EOF as
progress rather than terminal success.

For the private I2S HP AHB pair, `claim(pair, bus, trigger)` reserves both
directions and routes under the GDMA guard with distinct stationary owner tokens.
Reuse `BusState(bus)`, `Channels.can_claim`, `Channels.claim`,
`attachment_selector` and `Routes.attach`. Use the shared block clock claim and
`initialize_block` when the prior directional owner count was zero. Release
the block clock when the last direction owner leaves.
A slot, route or reset admission refusal unwinds under the guard. A failed
first-user reset proof retains the block gate in the bus owner and both pair
reservations, per the [exit table](#exits). The bus owner keeps the block
unavailable in that case. Block initialization follows reset proof. At pair
claim, mask both directions' IRQs, prove reset and PARK for both, clear raw
events, disconnect selectors and clear RX memory mode. Enable TX automatic
writeback, TX EOF mode as in `reset_direction` and both ownership checks.

An arm commit initializes the descriptor, fences, programs the selector and
link and writes LINK_START, all after preflight with link IRQ delivery disabled.
Record each committed arm under the same guard. `events(direction)` reads raw bits
without clearing. [Quiesce](#cleanup) issues LINK_STOP to every committed arm
and proves all PARK after STOP before pulsing any channel reset. PARK describes
the link FSM and can already be set with descriptors still owned. Require the
asserted and cleared IN/OUT channel reset readbacks and verify PARK after reset.
Disconnect each quiesced selector and restore its claim baseline. Capture raw
events before channel reset and again before exact W1C, then fence. Return both
snapshots. Reuse the register operations behind `idle`,
`reset_direction`, `clear_events` and `disconnect` (TRM §3.4 and IDF S31
`ahb_dma_ll.h:182–187,250–274,312–336,451–465,521–544,586–595`).
`release()` prechecks both slot and route owners and the idle baseline under
the guard, then commits both releases together using `Channels.release` and
`Routes.release`. The commit has no fallible step.

The generic `s31_dma_checks.Checks` adds `gdma_axi_m2m` and `gdma_lp_m2m`
with the same finite-chain, guards, IRQ, latched-EOF, cancellation/recovery
and changed-payload restart checks as HP AHB. Every bus also claims a sibling
channel during a copy, checks wrong-bus rejection, and leases a valid trigger
without starting a peripheral. Static storage retains any loan whose cleanup
cannot prove idle. Failure is reported as `cleanup_retained`, never skipped.
The checks run only in primary `main`.

## TIMG (step 4)

`hal.timer` on S31 is `timer.Group(.timg0)` / `Group(.timg1)`: stationary
caller storage whose entries take a `Timer` selector (`.t0`, `.t1`). Each
timer is claimed, configured, started, stopped, recovered and released on its
own; a handle may own one or both timers of its group, and a static per-timer
owner slot routes its IRQ. The pure contract (`timer/s31.zig`) holds the
phase machine, divider encoding, checked tick/target arithmetic and the latch
protocol. Duration conversion takes the XTAL source frequency and the
configured divider and computes `floor(source_hz * us / (1_000_000 * divider))`.
It rejects zero ticks and counts beyond 54 bits. `rate_hz` reports a rounded-down
whole-Hz rate for display or diagnostics.

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `claim(timer, ?interrupt)` | off only; ISR → `Busy`; supplied line and source must pass route admission | Leases the group gate (XTAL parent, no reset), saves and sets this timer's `T*_SRC_SEL` = 0 (XTAL) and `T*_CLK_EN` = 1, stops the counter and alarm, masks and acknowledges its event, divider 40, count 0, then publishes the route |
| `configure(timer, .{ .divider, .initial })` | configure family | Divider written with `T_EN` = 0 then `T_DIVCNT_RST`; count up, no auto-reload; loads `initial`; clears the alarm |
| `set_alarm(timer, ?Alarm)` | configure family | Writes target and reload; auto-reload only for `.periodic`, whose reload must lie below the target |
| `start(timer)` | start family | Acknowledges a stale event, enables this timer's IRQ bit only with an alarm and a line, sets `T_EN` and `T_ALARM_EN` |
| `read(timer, timeout_us, poll_limit)` | snapshot family; ISR → `Busy` | Writes `TxUPDATE` and waits for hardware to clear it within the SYSTIMER deadline and poll limit, else `SnapshotTimeout`; a failed clock sample returns `SystimerUnavailable` |
| `status`, `poll` | run in every claimed phase | Reconcile the raw alarm bit; when draining or stopping, latch the frozen final count and publish |
| `cancel`, `stop(timer, timeout_us, poll_limit)` | stop family; `stop` from ISR → `Busy` | Reconcile the latched alarm, then `T_EN` = 0, reconcile again, mask and acknowledge; stop drives status to ready or fails on the deadline |
| `recover(timer)` | ready without unread result, or fault; `Failed` while the sibling timer is claimed | Exclusive lease reset, whose flash-boot watchdog disable runs before return (TIMG-group:35–75), then this timer's configuration and alarm are re-applied |
| `deinit(timer)` | idempotent when unowned; ready without unread result | Stops and masks the timer, restores its IRQ line and priority, restores the saved source select and gate, releases the lease |
| `timer0/1_interrupt_handler` | core 0 only; parks an unowned route | Records the raw alarm bit for its timer only |

Events: the raw alarm bit is the only enabled event. W1C writes only that
timer's bit; the shared `INT_ENA_TIMERS` and HP_SYS_CLKRST words change by
read-modify-write under the core-0 mask, so the sibling timer and the
watchdog bits are preserved. A periodic alarm is progress: the record path
re-arms `T_ALARM_EN`, which hardware clears at each alarm (TRM §7.4.3), and
auto-reload copies the reload value (TRM §7.4.4). With an interrupt line,
the caller chooses a periodic interval well above the handler's run time
so foreground code can run between interrupts. A one-shot alarm is
terminal: the record path stops the counter (TRM §7.7.2) and enters draining;
the next `status`/`poll` latches the frozen count as `Completion.count`. An
alarm latched before stop froze the counter wins over cancellation, as for
GDMA EOF. If the final latch does not complete within the service backstop,
the timer faults and only exclusive recovery publishes, with `count = null`.

Two refinements of the planning tables follow from the hardware. First,
claim does not reset the group: the group reset re-arms the flash-boot
watchdog and clears the sibling timer, so only `recover` resets, and only
when this handle's lease is the group's only lease. Second, the periodic
`alarms` count is a lower bound: two alarms between records are one record.
Alarm targets are absolute counter values; a target already passed fires at
once (TRM Table 7.4-1). `target_after` rejects a non-wrapping distance
greater than 2^53 ticks with `InvalidAlarm` because it would also fire at
once. Periodic alarms require the target to be 1 through 2^53 ticks above
reload (TRM Table 7.4-1, scenarios 1–3). The RTOS tick and all deadlines stay
on SYSTIMER.
For both TIMG and RMT, `stop` propagates `SystimerUnavailable` if it cannot
sample the clock. The first sample precedes cancellation. After cancellation,
`status` and `poll` can still drain the stopped operation.

The no-wire `timg_all` check runs once per group with all four IRQ lines
installed in the core-0 table: off-handle admission, double claim, both
timers free-running against SYSTIMER over 5 ms (1 MHz within 1% plus read
skew), `Busy` for start/alarm/configure while active, frozen count after
stop, one-shot IRQ alarm and periodic reload alarms on each timer while its
sibling stays active, snapshot timeout, refused shared reset, and exclusive
reset with the watchdog word checked afterwards. The snapshot-timeout case
gates `T0_CLK_EN` from the test so `TxUPDATE` cannot complete; that the
latch stalls with its counter clock gated is a hypothesis this check tests on
the board. Claim must leave `WDTCONFIG0` unchanged. The checks run only in
primary `main` before secondary launch.

## RMT (step 5)

`hal.rmt` on S31 is `rmt.Group` plus `rmt.Tx` and `rmt.Rx`: stationary
caller storage. The group owns the clock lease, RAM power and the one shared
`RMT` interrupt line; each channel handle claims one TX channel (0–3) or one
logical RX channel (0–3, RAM block and registers 4–7) of an initialized group
and carries its own generation. Static owner slots route the shared IRQ to
every claimed channel. The pure contract (`rmt/s31.zig`) holds event bits,
the RAM binding, the RX writer-offset arithmetic, WS2812 frame packing and
decoding, and the channel machine; `rmt/items.zig` holds the shared `Item`
and `encode_ws2812`, re-exported unchanged for C3/C6/H2.

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `Group.init(?interrupt)` | off only; ISR → `Busy`; supplied line and source must pass route admission | Leases `.rmt` (XTAL parent) and resets the group, which needs the only lease (RMT:80–92; `rmt_common.c:44-45`); saves and sets `RMT_CTRL0` source XTAL, integral 1, numerator 0, denominator 1 (`rmt_common.c:212`); RAM powered by the PMU, shut down only in low-power stages; NONFIFO access; all events masked and cleared; no TX sync group (`rmt_hal.c:11-21`); then publishes the route |
| `Group.rate_hz`, `status`, `interrupts_seen` | any; `status` reports off/ready | Reads only |
| `Group.recover()` | `Busy` while any channel is claimed | Exclusive lease reset, then the init register setup again |
| `Group.deinit()` | idempotent when unowned; `Busy` while any channel is claimed | Masks and clears every event, restores the IRQ line, the saved RAM power word and clock fields, releases the lease |
| `Group.interrupt_handler` | core 0 only; parks the route with no owner, without RMT MMIO | Records done/error for claimed channels with an enabled pending event; masks and acknowledges events nobody owns |
| `Tx/Rx.claim(group, channel, config)` | off only; `Unavailable` without an initialized group; `Busy` for a claimed channel; RX idle threshold 0 → `InvalidConfig` | Stops the channel, resets its divider counter and RAM pointers, masks and clears its events (`rmt_hal.c:31-47`); one block, no wrap, loop or carrier (`CARRIER_EN` resets to 1); TX idle output enabled at the configured level |
| `configure(config)` | configure family | Re-applies the channel configuration with `CONF_UPDATE` (TRM §32.3.6) |
| `Tx.start(codes)` | start family; codes must hold a zero duration within one block | Resets RAM pointers, copies the codes up to the terminator, clears and (with a line) enables done/error, then `CONF_UPDATE` and `TX_START` (RMT:269–274) |
| `Rx.start(buffer)` | start family; `buffer` of at least one block | Zeroes the block as APB owner, resets pointers, returns the block to the receiver, clears and enables done/error, `RX_EN` with `CONF_UPDATE` |
| `status`, `poll` | every claimed phase | Record done/error; when draining or stopping, check channel idle once. After idle, reconcile late events, then for RX read the frozen writer offset, copy as APB owner and publish |
| `cancel`, `stop(timeout_us, poll_limit)` | stop family; `stop` from ISR → `Busy` | Record latched events, then `TX_STOP` or `RX_EN` = 0 with `CONF_UPDATE`, record again; stop drives status to ready or fails on the deadline |
| `recover()` | ready without unread result, or fault | Requires an idle FSM before resetting channel pointers and reapplying configuration; siblings and the group are untouched |
| `deinit()` | idempotent when unowned; ready without unread result | Stops the channel, masks and clears its events, releases the route |

Events: done and error are the only enabled events; threshold and loop events
stay masked and are cleared at start. Bits are TX done 0–3, TX error 4–7, RX
done 16–19, RX error 20–23 (RMT:41–48), asserted against the generated
`INT_RAW` layout at compile time. W1C writes only the recorded bits; the
shared `INT_ENA` and `RMT_CTRL0` words change by read-modify-write under the
core-0 mask. Done is terminal; the channel error is failure and wins over
done and stop; done latched before stop froze the channel wins over stop. The
record path requests stop when the generation ends. Both RX disable and
TX stop cross the configuration update in TRM §32.3.6 and Table 32.3-1
(IDF `rmt_ll.h:283-288,575-580`). The write-trigger `CONF_UPDATE` has no
completion readback. The HAL checks `CHnSTATUS.STATE` for zero, the reset
state in TRM registers 32.9–32.10 and the value that the board reports at RX END.
TRM §§32.3.4.1 and 32.3.5.1 describe the return to idle. TX uses the same
gate because its stop takes effect after the synchronized update.

While the FSM is nonzero, RX retains RAM ownership and the operation stays
in its draining or stopping phase. Each service call takes one idle sample
under the mask. The existing stop deadline and poll limit bound retries
outside the mask, with exhaustion retaining ownership in fault. Once idle,
service reconciles late events before reading the frozen `MEM_WADDR_EX`
(writer offset = `MEM_WADDR_EX` − 48 × (4 + m), RMT:654–656) and copying RX
RAM as APB owner. This follows IDF's RX END path, which disables RX before
reading the writer offset and takes APB ownership for the copy
(`rmt_rx.c:588-604,651-656`). The HAL then publishes `Completion.items`.
A writer offset outside the block faults the channel.

On S31 revision v0.0 in RAM mode, a full RX block stops writes but raises no ERR,
although TRM §32.3.5.1 says that it does. While RX stays enabled, the natural END
arrives with `CHnSTATUS.MEM_FULL` (bit 26) once the input passes the idle
threshold. IDF is no evidence here, because its RX error check is compiled out on
this chip (`rmt_rx.c:659-670`).

| Event | Active RX | Draining/stopping | Ready | Clear |
| --- | --- | --- | --- | --- |
| RAM fills without terminal | Remain active; writes cease; no completion | Stop alone reports stopped unless END/ERR latched | No generation | No synthetic interrupt |
| END with `MEM_FULL` | Failed with frozen full count | Reconcile failed before stop result | Retain terminal | Capture status before W1C |

`MEM_FULL` counts only for RX and only together with a terminal interrupt, on all
four RX channels. The channel captures status before acknowledging or quiescing,
in the ISR, poll and cancel paths, and cancel also reconciles events that latch
while it quiesces. Continuous input has no finite completion bound, so the caller
bounds such a receive with `stop`. ERR fails, also together with END. END with neither ERR nor `MEM_FULL` is done.
(`rmt_reg.h:1149-1196`, `rmt_ll.h:41-48`.)

`diagnostics()` consumes nothing. `latched = true` marks registers captured while
recording END or ERR, before acknowledging the interrupt; otherwise the values are a
live snapshot. The capture and the consumed completion stay readable while the handle
is claimed, until its next successful start or `deinit`. The board report prints the
outcome, the item count (null for a writer offset outside the block), `INT_RAW`, the
RX channel status, `latched`, and `tx_active`, which is set while TX was started
without a successful stop.

Rules:

- The group carries no generation, so it has init, status, recover and
  deinit but no configure, poll or stop; its clock is fixed at XTAL / 1 and
  each channel divides it (`DIV_CNT`, 0 = 256; TRM §32.3.3).
- TX draining: the protocol reset policy is part of the frame.
  `pack_ws2812` writes the GRB bits, one low code of `reset_low_ticks` split
  across both halves, then the terminator, after checking capacity; TX done
  therefore arrives after the reset low, and `IDLE_OUT_EN` holds the pin at
  the idle level until the next start. Draining is the done-to-publish step.
- RX copies the counted codes plus the word at the writer position, at most the
  48 words of the block; the start sequence zeroed the block, so that word is either a final partial
  code or an end marker. Decoding stops at the first zero duration and
  rejects a high pulse that falls in both WS2812 timing windows.
- Group deinit restores the RAM power word found at init instead of forcing
  low power as `rmt_hal.c:24-28` does. The S31 LL never sets
  `SYS_CONF.CLK_EN` (the C6 binding does); this driver follows the S31 LL,
  which `rmt_led_loopback` tests on the board.
- The check provokes RX RAM full (the overflow rule above), but not the TX
  error: start rejects an unterminated block, the TX error's documented
  cause (TRM §32.4).

The `rmt_led_loopback` check routes TX0 (output 246) to GPIO60 with the pad
input enabled and RX0 (input 246) from the same pad, with the RMT IRQ on a
core-0 line. It sends red, green and blue at about an eighth of full
brightness with 0.5 s holds: the first frame with CPU interrupts disabled
(polled delivery), the others by IRQ. Every frame's RX pulses must decode to
the GRB bytes sent, each duration within 4 ticks (100 ns) and every level
correct. It then checks `Busy` while active, a TX stop inside a long reset
low (`stopped`): a bounded RX completion wait and decoding all 24 bits
establish that the data ended and the pad stayed low for the RX idle
threshold (TRM v0.2 §32.3.5.1). Cancellation reconciles any natural TX
completion; the report's `stop_window` distinguishes `reset_low` from
`completed` (a missed window fails). It also checks an RX stop with no
edges (`stopped`, no codes), the RX
RAM-full failure from hardware repetition of a 40-code frame, channel
recovery, a final verified off frame, `Busy` for group recover/deinit while
channels are claimed, release, and that GPIO60's IO MUX, output select,
output enable and input 246 select read back as saved. It proves MCU-side
pulses only, not light, Q1's 5 V waveform or LED timing margins; red, green,
blue and off are for a human observer. The check runs only in primary
`main` before secondary launch.

Both TIMG and RMT qualification waits have a 10,000,000-poll backstop in
addition to their SYSTIMER deadline, including the color holds and reset
observation. A frozen counter therefore fails the check and reaches cleanup.
The RAM-full check requires a failed 48-item terminal and captured MEM_FULL;
continuous TX (`rmt_ll.h:322-325`) keeps repetitions inside the RX idle window without
software submissions between them. TX repeats for 2 ms, which fills the block within
two frames, then stops within 10 ms or 100,000 polls so that the line idles. The stop
is attempted even when that wait fails. After the check has consumed TX's
`stopped` completion, it polls RX for up to 10 ms for the failed terminal, which may
already be latched. The 300 us reset low stays below the RX idle threshold used for
this step, 32,767 ticks at 40 MHz or 819.175 us
(`rmt_ll.h:523-535,602-604`, `rmt_rx.c:395`), and its final 150 us half exceeds the 10 APB clock periods plus 19 RMT
source-clock periods that TRM equation (32.3) requires in continuous TX
(§32.3.4.4). The check restores single-shot TX on every exit once it has changed
it. After the expected failure it recovers the RX channel and then restores the normal RX
idle threshold of 2,000 ticks (50 us). Driver snapshot and stop waits retain their
caller poll budgets;
TIMG final-count service also has bounded latch polls and attempts.

## I2C (step 6)

`hal.i2c` on S31 is `i2c.Bus`: stationary caller storage for HP I2C0 or
I2C1 in master mode, polled, with 7-bit addresses. Each bus supports a
single controller. Arbitration detection stays disabled (TRM Register
26.11). The shared `ArbitrationLost` error is unexpected in this
configuration. `Bus.handle()` returns
`i2c.I2C`, a by-value reference that carries the blocking and vectored
aliases `hal.drivers.I2C_Device` and `I2C_DatagramDevice` call, so S31
enables `hal.drivers` with the C3/C6/H2 adapter code unchanged; no adapter
claims or initializes the bus. The pure contract (`i2c/s31.zig`) holds the
event bits, timing (the H2 model of `i2c_logic.zig`, which matches
I2C:186–220), the segment plan, vectored gather/scatter, address checks and
the machine; it reuses `i2c_logic.Command` and `read_commands`. Slave mode,
LP I2C, 10-bit addresses, an interrupt line and DMA are not implemented.

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `Bus.claim(instance, config)` | off only; ISR or an owned instance → `Busy`; a rate the fields cannot express → `InvalidConfig` | Leases `.i2c0`/`.i2c1` (XTAL parent) and resets the controller; saves the `I2Cn_CTRL0` source and divider fields, selects XTAL with the integer divider of the timing (I2C:226–245,843–857); master mode, open-drain outputs, arbitration off, MSB first, FIFO mode (`i2c_hal.c:39-50`), SCL/SDA filter, bus timing as `i2c.zig:set_timing`, `TO` from the SCL period, every event masked and cleared, FIFO resets, `CONF_UPGATE` |
| `configure(config)` | configure family | Recomputes timing at the leased APB rate and programs it again |
| `connect_pins(sda, scl)` | configure family | Open-drain pads with pull-ups, output and input enabled, matrix outputs and inputs 68–71 (Matrix:148–155); the pads stay with the caller at deinit |
| `transaction(address, writes, reads)` | submit family; reserved address → `TargetAddressReserved` | Starts the first segment: FIFO resets, events cleared, address byte and write bytes into `DATA`, the segment's commands into `COMD0–7`, `CONF_UPGATE` then `TRANS_START` (`i2c_hal.c:98-102`) |
| `status`, `poll` | every claimed phase; public `poll` returns `Busy` during a blocking generation | Record and acknowledge master events, drain read bytes of a finished segment, load the next segment or a cancellation list, reset the FSM after timeout, arbitration loss or a FIFO fault; publish once the bus is idle |
| `diagnostics()` | every claimed phase | Reads only: events seen in the generation, `SR`, `COMMANDn_DONE`, segment and FSM-reset counts, RX shortfall |
| `cancel`, `stop(timeout_us, poll_limit)` | stop family; `stop` from ISR → `Busy` | Record latched events, then cancel the machine and record again; a running segment is not cut (see below); `stop` drives status to ready or fails on the deadline |
| `recover()` | ready without unread result, or fault | Exclusive lease reset, configuration again, FSM reset with nine SCL pulses (I2C:782–820), bounded wait for the pulses; returns `Failed` and stays in fault unless both pads read high (or, without pins, `BUS_BUSY` is 0) |
| `deinit()` | idempotent when unowned; ready without unread result | Masks and clears every event, restores the clock fields, releases the lease |
| `I2C.write_blocking` and the other five aliases | submit family with a reserved generation, then poll privately to completion | See the blocking rules below |

Segments: the hardware has 8 command registers and a 32-byte FIFO
(I2C:28–30). The first write segment carries RSTART, WRITE of the address
and up to 31 data bytes; a continuation carries WRITE of up to 32 bytes. A
read starts with RSTART and WRITE of the read address, then up to 31 bytes
from `read_commands`, the last byte NACKed. A segment ends in END (the
transaction continues) or STOP (the last one). No writes and no reads is an
address-only probe: RSTART, WRITE of the address, STOP. Opcodes follow
I2C:54–58.

Events: END_DETECT (3), ARBITRATION_LOST (5), TRANS_COMPLETE (7), TIME_OUT
(8), NACK (10), SCL_ST_TO (13) and SCL_MAIN_ST_TO (14), asserted against the
generated `INT_RAW` layout. Nothing is enabled in `INT_ENA`. The first
list clears stale events. Continuations, including cancellation lists, acknowledge
only the bits recorded by the service snapshot. A timeout can release
SCL at END and return the controller to idle (TRM §§26.4.9–26.4.10).
After programming the next list, read `INT_RAW` once immediately before
`TRANS_START`. A pending master error skips the trigger and leaves the
list unstarted. The next service step records the error through the
normal failure path. An error arriving between the last read and the
trigger remains latched for that same failure path.

END_DETECT and TRANS_COMPLETE are progress until the STOP segment
completes. Failure priority follows I2C:1079–1100: arbitration
loss, then NACK, then timeout; the first failure is kept. A failure closes
the segment and moves to stopping: after NACK the controller sends STOP
itself (`i2c_master.c:588-605`). Timeout, arbitration loss, TX FIFO
underflow and RX FIFO overflow require an FSM reset and nine SCL pulses.
So does an error, including NACK, after a cancellation list was issued or an
automatic STOP was expected. Service resets the FSM at most once per
generation and checks idle in a later snapshot because the timeout
itself can leave the controller idle (TRM §26.4.9). FIFO transfer
errors report `execution_incomplete` (TRM §26.7). A STOP before a nonfinal
list's END also ends it with that outcome. Check the WRITE command's
DONE bit for address and payload writes (TRM Register 26.26 and following). Before
draining reads, cap the count to `SR.RXFIFO_CNT` (TRM Register 26.18).
A short read scatters and counts the available prefix, ends the operation
with `execution_incomplete`, and issues the same cancellation list as a full read at END.
Every generation, success or
failure, publishes only when `SR.BUS_BUSY` is 0 and no SCL pulse train is
running: the bus-idle proof of draining.

Refinements of the planning tables:

- A running command list cannot be cut without an FSM reset. `cancel` while
  a segment runs records `stopped` and waits: an END boundary is followed by
  a cancellation list, the last segment's own STOP ends it, and an error ends
  it as above. After a write END the list is bare STOP. After a read END it
  clocks one byte with NACK before STOP (TRM §26.6.8, UM10204 §3.1.6).
  That byte stays in the FIFO until it is reset and does not contribute to
  the caller's buffer or count. An error during either cancellation list
  follows the same single-reset recovery rule.
- A completed segment is drained and counted before deciding whether to
  launch at END. That includes a segment whose END and a timeout latch
  together, because SCL held low at END can time out before the next
  service (TRM §26.6.4.1). An expired stop leaves that progress available on recovery.
  Untimed service during a blocking generation records the same progress
  and leaves the boundary pending for the next deadline-checked service.
- The pause at an END boundary lasts until the next `status`/`poll`, so the
  caller's service cadence bounds it; the hardware `TO` and SCL state
  timeouts may end a transaction whose caller stops servicing.
- Blocking aliases: a null timeout waits `default_timeout_us` (1 s); the
  deadline bounds the whole repeated-START transaction. On expiry they call
  `stop` with room for one segment and return `Timeout`; if that stop fails
  they attempt `recover`. A bus in fault is recovered before the next
  transaction, as `i2c_master.c:682-683` does after a timeout; an unread
  terminal that recovery publishes for another caller stays for that
  caller, and the submission returns `UnknownAbort`. A zero-length read
  sends nothing. `write_then_read` with an empty write is a plain read, not
  an address write followed by a read. Outcomes map to `NoAcknowledge`,
  `ArbitrationLost`, `Timeout`, and `ExecutionIncomplete` for the
  corresponding machine failures. Admission results (`Busy`,
  `Unavailable`, `Failed`) map to `UnknownAbort`, the only general error the
  portable set has. Calling an alias from an ISR is `UnknownAbort`.

The `i2c_no_peer` check runs both controllers in turn on GPIO35 (SDA) and
GPIO54 (SCL) with the internal pull-ups and no peer, at 100 kHz. It checks
the matrix output and input selects and open-drain bits by readback, waits
(bounded in time and reads) for both pads high, and requires NACK from an
address-only probe, a 3-byte write, a 40-byte write spanning two segments, a
4-byte read and a combined write/read to an absent address, then NACK
through `hal.drivers.I2C_Device` and `IoError` through
`I2C_DatagramDevice` over the same handle: success fails the check. It
then requires `TargetAddressReserved` for 0x78, routes GPIO54
to a GPIO output driving low (confirmed by reading the pad), requires
`Timeout` from a write and reports whether a controller timeout event or the
deadline stop ended it, releases the pad, requires `recover` to succeed and
a NACK again. On failure it prints the stage, instance, the error seen,
events seen, `SR`, `COMMANDn_DONE`, FSM resets and both pad levels. The pad
IO MUX, matrix and output registers and inputs 68–71 are restored. It cannot
prove an acknowledged transfer, a repeated START against a real target,
clock stretching or arbitration; acknowledged transfers and their cancellation have
host tests only. The check runs only in primary `main` before secondary launch.

## SPI (step 7)

`hal.spi` on S31 is `spi.Bus`: stationary caller storage for GPSPI2 or
GPSPI3 in master mode, polled, single-line MOSI/MISO through the CPU data
buffer. `Bus.handle()` returns `spi.SPI`, a by-value reference with the
blocking and vectored aliases `hal.drivers.SPI_Device` calls
(`write_blocking`, `writev_blocking`, `read_blocking`, `readv_blocking`,
`transceive_blocking`, `transceivev_blocking`), and `spi.BitMode` has the
C3/C6/H2 members, so `SPI_Device` compiles unchanged. The pure contract
(`spi/s31.zig`) holds the event bits, the SPI_CLOCK divider search, mode
bits, length admission, chunk planning, data-buffer packing and the
machine; the leaf reuses the I2C contract's vectored `gather`/`scatter`.
TRM v0.2 has no SPI chapter (chapter 41 is "to be added later"), so every
register fact below cites IDF. Chip-select outputs, dual/quad/octal lines,
3-wire (SIO) mode, slave mode and an interrupt line are not
implemented; CS is a GPIO that `SPI_Device` drives. [DMA](#spi-dma-step-8) is step 8.

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `Bus.claim(instance, config)` | off only; ISR or an owned instance → `Busy`; an unreachable rate → `InvalidConfig` | Leases `.gpspi2`/`.gpspi3` (XTAL parent) and resets the controller; saves the `GPSPIn_CTRL0` source and divider fields and selects XTAL, HS ÷1, MST ÷2: a 20 MHz functional clock, as `spi_master.c:409-425,684-688` choose (SPI:233–241) an even source pre-division of at least 2. Then `spi_ll_master_init` (SPI:256–282), every event masked and cleared, data lines idle high (SPI:48,937–943), CS0–2 disabled, mode and bit order, `SPI_CLOCK`, and `CMD.UPDATE` with a bounded wait. A wait that expires releases the claim and returns `Failed` |
| `configure(config)` | configure family | Programs rate, mode and bit order again; an expired `UPDATE` wait faults the bus |
| `connect_pins(pins)` | configure family | SCK and MOSI as push-pull matrix outputs, MISO as a matrix input (SPI2 53/55/54, SPI3 47/49/48; Matrix:103–147). MOSI and MISO may be the same pad: output and input are then both enabled. SCK keeps its input enabled so its level can be read. The pads stay with the caller at deinit |
| `transfer(tx, rx)` | submit family; empty, or both sides non-empty with unequal totals → `InvalidLength` | Loads the first chunk of at most 64 bytes: events cleared, CPU FIFOs reset (SPI:388–403), `W0–W15` written little-endian (SPI:493–501), `USER` (full duplex when both sides are non-empty, MOSI and MISO phases per side), `MS_DLEN` = bits − 1 (SPI:995–1000), `UPDATE`, then `USR` (SPI:343–355) |
| `status`, `poll` | every claimed phase | Record and acknowledge events, read the finished chunk's RX bytes from `W0–W15` (SPI:545–556), load the next chunk; publish after the last chunk |
| `diagnostics()` | every claimed phase | Reads only: events seen, `SPI_CMD`, chunk count, `UPDATE` timeouts, the programmed `SPI_CLOCK` and `SPI_CLK_GATE` |
| `cancel`, `stop(timeout_us, poll_limit)` | stop family; `stop` from ISR → `Busy` | Record latched events, cancel the machine, record again; the shifting chunk completes and counts, no chunk follows; `stop` drives status to ready or fails on the deadline |
| `recover()` | ready without unread result, or fault | Exclusive lease reset, source clock and configuration again; returns `Failed` unless `UPDATE` clears and `USR` reads 0 |
| `deinit()` | idempotent when unowned; ready without unread result | Masks and clears every event, restores the clock fields, releases the lease |
| `SPI.write_blocking` and the other five aliases | submit family through `transfer`, then `poll` to completion | See the blocking rules below |

Clock: the divider search is `spi_ll_master_cal_clock` (SPI:832–905) at 50 %
duty over N 2–64 and pre 1–16, restricted to rates at or below the request:
the bus never runs faster than asked. The exact source-to-divider ratio
must be within 1/16 of the request before the reported rate is rounded down
to whole Hz. Zero, rates above 20 MHz and rates below 20 MHz / 1024 return
`InvalidConfig`. A request of exactly 20 MHz sets `CLK_EQU_SYSCLK`.

Events: `DMA_INT_RAW` TRANS_DONE (12) and the master async-FIFO errors
RX_AFIFO_WFULL (17) and TX_AFIFO_REMPTY (18), asserted against the generated
layout; nothing is enabled in `DMA_INT_ENA`. A chunk ends when TRANS_DONE
has latched and `CMD.USR` reads 0; TRANS_DONE is not acknowledged while
`USR` still reads 1, so a completion is never lost between the two reads.
A FIFO error moves the transfer to stopping, ends it once the shift has
ended, and replaces `stopped` or `done`; the failing chunk does not count.
Without DMA, draining is the instant after the last chunk's RX bytes are
read: there is no second direction to wait for.

Refinements of the planning tables:

- A transfer longer than 64 bytes is a series of CPU-buffer transactions;
  SCK pauses between chunks until the next `status`/`poll`, so the caller's
  service cadence bounds the gap. A device that needs one continuous
  transaction longer than 64 bytes needs the DMA path (step 8).
- A one-direction read drives no MOSI data; the line idles high
  (`SPI_LL_MOSI_FREE_LEVEL`, SPI:48).
- Blocking aliases: a lane mode other than `single_two_wires` returns
  `Unsupported`; an empty transfer returns at once, as `hal.spi` on
  C3/C6/H2. The deadline is twice the wire time of the transfer (8 SCK
  periods a byte plus one per chunk) plus 1 ms and 20 µs per chunk; on
  expiry they `stop` with room for one chunk and return `Timeout`, and if
  that stop fails they attempt `recover`. A bus in fault is recovered before
  the next transfer; an unread terminal that recovery publishes for another
  caller stays for that caller, and the submission returns `IoError`. Admission errors, mismatched duplex lengths and FIFO
  errors map to `IoError`, the portable set's general error; calling an
  alias from an ISR is `IoError`.

The `spi_fifo_loopback` check runs both controllers in turn with SCK on
GPIO35 and MOSI and MISO on GPIO54 with its pull-up, at 1 MHz. It checks
the matrix output and input selects by readback. For each of modes 0–3 it
waits (bounded in time and reads) for SCK to read its idle level, then
requires full-duplex loopback of 1, 4, 63, 64, 65 and 200 bytes and SCK at
its idle level afterwards. It then requires a 65-byte LSB-first loopback,
`write` and `writev` through `hal.drivers.SPI_Device`, a 70-byte `readv` of
all 0xff (MOSI idle high), `Unsupported` for quad and one-wire lanes,
`IoError` for unequal duplex lengths, `InvalidLength` for unequal and empty
transfers and `InvalidConfig` for 1 kHz. Last, it starts a 200-byte
transfer, confirms `CMD.USR` reads 1, stops it and requires a `stopped`
result of exactly 64 correct bytes, then a fresh 65-byte loopback. On
failure it prints the stage, instance, mode, length, the first mismatching
index with the bytes sent and read, the stopped byte count, events seen,
`SPI_CMD`, chunk count, `SPI_CLOCK`, `SPI_CLK_GATE` and the SCK level. The
pad IO MUX, matrix and output registers and inputs 48 and 54 are restored.
It cannot prove CS timing, an external device's sampling, high-speed pad
timing or multi-line operation. The check runs only in primary `main`
before secondary launch.

### Entry context

Every hardware entry of the I2C and SPI buses first calls
`primary_guard.require_primary`, before inspecting storage. It then samples
`irq.current_level()` before any other work. A disallowed ISR entry returns
`Busy` without reading the handle, owner tables, clock or MMIO. This
context restriction applies before the phase-family tables above, which
still determine foreground admission. `Bus.handle` is a guarded reference
constructor with no ownership or MMIO read.

| Type | Public entries | ISR contract | Phase family / serialization |
| --- | --- | --- | --- |
| SPI `Bus` | `claim`, `configure`, `connect_pins`, `claim_dma`, `transfer`, `transfer_dma`, `status`, `poll`, `cancel`, `stop`, `recover` | No: `Busy` | Earlier families; foreground-only servicing |
| SPI `Bus` | `diagnostics` | Yes | Claimed, non-consuming snapshot under mask |
| SPI `Bus` | `deinit` | Yes | Release family; `Busy` while an entry holds the bus |
| SPI `Bus` | `handle` | Yes | Return adapter reference; no lifecycle change |
| I2C `Bus` | `claim`, `configure`, `connect_pins`, `transaction`, `stop`, `recover` | No: `Busy` | Earlier families; configuration/recovery may require a handshake |
| I2C `Bus` | `status`, `poll`, `cancel` | Yes | Owner check and bounded FIFO/register reconciliation. Public `poll` returns `Busy` while a blocking caller owns the generation. |
| I2C `Bus` | `diagnostics`, `deinit`, `handle` | Yes | Snapshot, release family, reference constructor respectively |

Portable SPI aliases `write_blocking`, `writev_blocking`, `read_blocking`,
`readv_blocking`, `transceive_blocking` and `transceivev_blocking` refuse ISR
calls with `IoError`. I2C aliases `write_blocking`, `writev_blocking`,
`read_blocking`, `readv_blocking`, `write_then_read_blocking` and
`writev_then_readv_blocking` refuse them with `UnknownAbort`. Apply the
context check even to an empty request, before any no-op shortcut. Adapter
vtables retain their existing error translations. No portable error set
changes. These explicit errors refine the generic blocking-ISR `Busy` rule.

Critical sections use `microzig.interrupt.enter_critical_section()` with
an immediate `defer cs.leave()`. The outermost section remains held across
nested locked helpers; no helper restores interrupts behind its caller.
Sections exclude every core-0 ISR, including nesting. Core 1 still faults
and parks; these are not multicore locks. Never hold a mask across a wait,
variable-length copy or callback.

SPI pins its bus with `entry_active`, set under the mask, while an entry
works outside it (the `UPDATE` handshake, servicing, stop and recovery).
The pin is not a lock an ISR waits on: competing state-changing entries,
including deinit, return `Busy`, and snapshot-only diagnostics may read it.
Every return clears the pin under the mask, including timeout and fault
returns.

## SPI DMA (step 8)

One SPI transaction of up to 32768 bytes (18-bit `MS_DATA_BITLEN`,
SPI:995–1000) moves between DMA SRAM buffers and the shift register without
the CPU. The bus owns both directions of one AXI GDMA channel pair as private
storage and drives them through the public `gdma.Channel` entries. There is
no shared handle, no callback and no interrupt line: only a foreground call
on the bus advances a transfer, so no ISR can observe a half-made
transition.

| Entry | Admission | Effect |
| --- | --- | --- |
| `Bus.claim_dma(pair)` | configure family; a bus that already has a pair, or a pair with a claimed direction → `Busy` | Claims TX and RX of that AXI pair without interrupt lines and attaches both to this controller's trigger (DMA-map:28–29,60–61). A failure releases what it claimed. The pair stays with the bus until `deinit` |
| `Bus.transfer_dma(tx, rx, output, input, timeout_us, poll_limit)` | submit family; no pair → `Unavailable`; both sides empty, unequal non-empty lengths or more than 32768 bytes → `InvalidLength`; every used buffer and used descriptor prefix must satisfy invariant 6 and be pairwise disjoint, as `Copy.start` checks its four regions; an ISR → `Busy` | Checks every argument and phase first, then starts RX DMA, starts TX DMA, resets the DMA FIFOs, enables the requests of the used sides (`spi_hal_iram.c:213-226`), programs `USER` and `MS_DLEN`, applies `UPDATE` and triggers the shift, RX before TX as `spi_master.c:735-760`. Returns the generation |
| `status`, `poll` | as step 7 | One service step, below |
| `cancel` | as step 7 | No effect on a DMA transfer. GPSPI has no abort that keeps the FIFOs and DMA consistent, and IDF's master has none, so the transaction runs to its end |
| `stop(timeout_us, poll_limit)` | as step 7 | Checks the stop budget before each DMA service step. On expiry it takes the same fault transition as a service step: requests disabled, generation and loans kept |
| `recover()` | as step 7 | Below |
| `deinit()` | as step 7 | Also releases both channels in the same critical section. A ready bus with no unread result has both channels ready, idle and without a terminal, and only bus entries touch them, so their release cannot refuse |

Descriptor storage is `gdma.descriptor_type(.axi)`, one per 4092 bytes of each used
direction. An unused direction stays claimed and ready; it is never started
and never consulted for a result. Buffers and descriptors stay borrowed until
the terminal is polled. CPU-buffer transfers on the same bus are unchanged and
never enable a DMA request.

While a DMA transfer is active, only its service step reads or clears the
controller's events. `configure`, `connect_pins`, `claim_dma`, both submissions
and the blocking aliases check for it first and refuse without touching an
event, so a refused call cannot lose the transfer's TRANS_DONE.

### Phases and service

A DMA transfer has two ways to go: it completes, or the bus faults.

| Phase | Hardware | Left by |
| --- | --- | --- |
| ready | Shift and both channels idle, requests disabled | `transfer_dma` → active |
| active | Shift and DMA running | A service step sees completion → ready with `done`; it sees any failure → fault |
| fault | Requests disabled; DMA may still hold descriptors; loans retained | `recover` → ready with the failed result |

A service step samples the clock and checks the deadline first; when it has
expired, the bus faults without polling the channels. Otherwise it calls
`Channel.poll` once on each used channel that has not reported yet and keeps
the completion it returns. It records the controller last, so a FIFO error that
latches while the channels are polled is still seen. It applies the first
matching row:

| Seen | Result |
| --- | --- |
| A FIFO error latched in this transfer, a used channel that reported a failure, or an expired deadline | Disable requests, keep the cause, enter fault |
| TRANS_DONE latched, `CMD.USR` reads 0, and every used channel has reported success for its full length | Disable requests, publish `done` with every byte |
| Anything else | Stay active |

The bus owns the one deadline. The channels get the same limits, sampled
later and spent at the same rate, so they act only as a backstop. A channel
that sees a DMA error stops itself, possibly while the shift still runs. That
is the one exception to the step-3 rule that the client ends its requests before
a DMA stop. It is safe because `LINK_STOP` only ends the channel's own
descriptor walk: the unanswered requests at most overflow or starve the SPI
FIFO of a transfer that has already failed, and `recover` resets both sides.
A stopped channel that cannot get its descriptors back never reports; the
deadline then faults the bus. The bus does not look at channel phases.

The watched events are TRANS_DONE, the master async-FIFO errors and, for each
used direction, `DMA_INFIFO_FULL_ERR` (RX) and `DMA_OUTFIFO_EMPTY_ERR` (TX),
asserted against the generated layout. All of them are cleared before the DMA
FIFOs are reset for each transfer. IDF's master clears the last two before
each transfer and never reads them. `RX_EOF_EN` stays 0, so the RX EOF comes
from the end of the transaction (`spi_ll.h:301,473-480`).

`transfer_dma` takes the transaction deadline from its entry sample and checks
it once more just before it triggers the shift. The channel starts and `UPDATE`
have their own bounded operations. Every refusal
comes before the first channel start and leaves the bus ready with no result.
After that start the operation is accepted: a failed step (the TX channel's
own start, an `UPDATE` that never clears, or a deadline that check finds expired)
faults the bus without triggering
the shift, and the call still returns the generation. The clock is not read with
interrupts masked, so an interrupt between the check and the trigger can still
start a transfer whose deadline has just passed; the next service step then
faults it. `recover` clears it like
any other fault.

`recover` resets and reconfigures the controller as in step 7, which also ends
every DMA request. It then calls `gdma.Channel.abort` on both channels, which is harmless for
one that is already idle, and publishes one result: the kept cause, with no
bytes. A failed step leaves the bus in fault with its loans, and `recover` may
be called again. If it keeps failing, only a system reset frees the bus.

`Channel.abort(poll_limit)` is foreground-only and specific to AXI. It needs
the peripheral's requests to have ended. It sets
`IN/OUT_CMD_DISABLE` (TRM §3.4.4, no new bus commands), waits a bounded number
of reads for `IN/OUT_RESET_AVAIL` (TRM Registers 3.130 and 3.131, "reset is
valid"), checks that it still owns the faulted channel, pulses the channel reset, clears `CMD_DISABLE`, restores the
channel configuration and clears every latched event of that direction. IDF exposes the same bits as `axi_dma_ll_rx/tx_abort`
and `..._is_reset_avail`. The channel can then no longer reach memory, whatever
the descriptor owner bits say, so it returns to ready without a terminal and
its claim and route stay. If the bit never sets, the channel stays in fault and
the call returns `Failed`. Unlike the block reset of `Channel.recover` and
`Copy.recover`, it does not disturb other AXI channels, so both SPI buses can
fault and recover independently.

### Result contract

- `done` means every byte moved, and it is the only success.
- Any other result means the transfer failed. The buffers' contents are
  undefined and the number of bytes on the wire is unknown.
- The outcome names a cause that was seen (`fifo_error`, `dma_fault` or
  `timeout`). When several happen close together, or a completion and the
  deadline do, which one is reported is unspecified. Callers must not depend
  on it. The raw events and the channel outcomes are in `diagnostics()`.
- The deadline bounds how long the driver waits. It does not promise that the
  wire is quiet at that moment.

### Limits

- RX descriptors carry the exact remaining length. IDF rounds each RX
  descriptor up to 4 bytes (`spi_common.c:410-412`) because it may bounce into
  its own buffer. Here the caller loans the exact buffer; the board check
  covers odd lengths and every byte alignment, with guard bytes around the
  buffer. IDF asks for word-aligned buffers; this driver does not.
- No cache maintenance: internal SRAM on S31 is not reached through the L1
  cache. P4 defines `SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE`
  (`soc/esp32p4/include/soc/soc_caps.h:189`) and S31's `soc_caps.h` does not;
  PSRAM buffers remain rejected.
- In-place duplex (`tx` and `rx` overlapping) is `OverlappingMemory`.

The `spi_dma_loopback` check runs both controllers in turn with the step-7
pads at 1 MHz. It checks each refusal in the table above, full-duplex loopback
at lengths around the 64-byte buffer and the descriptor boundaries, TX-only and
RX-only transfers, a CPU-buffer transfer on the same bus afterwards, `stop`
during a transfer (requires `done` with every byte), and a transfer whose
deadline is shorter than its wire time (requires fault, `recover`, one
unsuccessful result with no bytes, then a good loopback). The deadline case
runs while the other bus also holds a channel pair. It cannot prove CS
timing, external DMA throughput or high-speed pad timing. The check runs only
in primary `main` before secondary launch.

Prior art: `gdma.Copy` owns a channel pair the same way and supplies the
memory checks; the step-7 machine supplies generations,
the terminal slot and fault recovery.

## LEDC (step 9)

`hal.ledc` on S31 is `ledc.Group(.ledc0)` / `Group(.ledc1)`: stationary caller
storage that owns one group of four timers and eight channels. It produces
fixed-duty PWM. There are no fades, dithering, phase offsets, overflow counting,
interrupts, DMA or sleep support. The function clock is XTAL. The pure contract
(`ledc/s31.zig`) holds the divider and duty checks and the admission rules.

No operation has a completion. Hardware applies a timer's first configuration
and a channel's idle level and pad routing at once. A new duty, a new timer
setting and the internal disable of a stopped channel take effect at the timer's
next overflow (TRM §§30.4.3.1, 30.4.4.2). A period can last up to about a second, so no entry
waits for it. The driver
therefore has no `poll`, `status` or `recover` and no generation.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| group off | Gate and memory as found | boot, `deinit` | `init` | foreground |
| group ready | Clocked, memory powered | `init` | `deinit` | foreground |
| group fault | Reset attempted but not confirmed by readback | failed `deinit` | repeated `deinit`; `init` returns `Busy` and every other entry `Unavailable` | foreground |
| timer unconfigured | Powered down | `init` | `configure_timer` | core-0 caller |
| timer configured | Counting | `configure_timer` | `configure_timer`, `deinit` | core-0 caller |
| channel stopped | Pad, if it had one, is a GPIO output at the idle level | `init`, `stop` | `start` | core-0 caller |
| channel active | Drives the pad from its timer | `start` | `stop` | core-0 caller |

| Field | Writer | Reader | Guard |
| --- | --- | --- | --- |
| group owner slot, clock lease, saved memory power and source select | `init`, `deinit` | every entry | core-0 critical section |
| timer bound to each channel | `start`, `deinit` | `start` | core-0 critical section |
| resolution of each timer | `configure_timer` | `start`, `set_duty` | core-0 critical section |
| timer, pin and idle level of each active channel | `start`, `stop` | `configure_timer`, `start`, `set_duty`, `stop`, `deinit` | core-0 critical section |
| stopped since its last start, of each channel | `start`, `stop`, `deinit` | `start` | core-0 critical section |
| duty-change-end flag (`INT_RAW`) of each channel | hardware; `stop` clears it | `start` | core-0 critical section |

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `init()` | `Busy` if the group has an owner or from an ISR | Leases the group gate (XTAL parent) and resets the group, which needs the only lease; a failure releases the lease and leaves the group without an owner; saves and sets the source select to XTAL; saves the memory power word and forces the memory on (`ledc_ll_mem_force_power_on`; TRM §30.7 step 3) |
| `configure_timer(timer, .{ .frequency_hz, .resolution })` | `Busy` while an active channel uses the timer; `InvalidConfig` for an unreachable rate | Powers the timer; writes resolution and divider with pause clear and the timer reset set, sets `TIMER_PARA_UP`, then clears the timer reset |
| `start(channel, .{ .timer, .pin, .duty, .idle_level })` | `Busy` for an active channel, a stopped channel whose stop has not reached its output, a channel bound to another timer, or a pad that an active channel of either group drives; `Unavailable` for an unconfigured timer; `InvalidDuty` | Drives the pad to `idle_level` as a GPIO; powers the channel; writes its timer selection, idle level, a high point of zero and the duty; writes the held range (below) and `DUTY_START`; connects the pad to the channel, then sets output enable and `PARA_UP` |
| `set_duty(channel, duty)` | `Unavailable` for a stopped channel; `InvalidDuty` | Writes the duty, `DUTY_START` and `PARA_UP` |
| `stop(channel)` | idempotent | Puts the pad back to the GPIO at `idle_level`; clears output enable with `PARA_UP`, reads the register back, clears the channel's duty-change-end flag, then writes `DUTY_START` and `PARA_UP` |
| `deinit()` | idempotent when unowned; `Busy` while a channel is active or from an ISR | Resets the group, then restores the memory power word and the source select and releases the lease; `Busy` for another gate lease changes nothing; a failed reset readback keeps ownership and lease in `group fault` |

Every entry requires core 0 and is one critical section. `configure_timer`,
`start`, `set_duty` and `stop` contain no wait, so core-0 ISRs may call them.
All arguments are checked before the first register write. An entry other than
`init` and `deinit` on a handle that does not own its group returns
`Unavailable`.

Rules:

- **Rate.** PWM frequency = XTAL / (divider × 2^resolution) (TRM §30.4.3.2).
  Resolution is 1 through 20 bits. The divider has 10 integer and 8 fractional
  bits, is rounded to the nearest step, and must be at least 1 and at most
  1023 + 255/256. Divider × 2^resolution must be at least 8 (TRM §30.4.3.3).
  With a fractional divider, single periods can differ by a few XTAL cycles;
  the average rate is exact to the step (TRM §30.4.3.1).
- **Duty.** The high time in timer ticks, 0 through 2^resolution. Zero is
  constantly low and 2^resolution constantly high, also at 20 bits: IDF lists
  the chips where that value overflows, and S31 is not one of them
  (`esp_driver_ledc/src/ledc.c:923-928`).
- **Held range.** A fixed duty is a fade with no step. `GAMMA_ENTRY_NUM` is 1,
  range 0 has direction up, one cycle, one fade and scale 0, and ranges 1
  through 15 are zero (`ledc.c:255-262,1094`). The ranges are 32-bit words at
  group base + 0x400 + 0x40 × channel (TRM Table 30.8-1). The SVD does not
  list them, so the driver addresses them from the group base, as RMT does
  for its RAM.
- **Live duty.** The duty is one register and the held range never changes, so
  an overflow between the duty write and `PARA_UP` applies either the old or
  the new duty, never a mixture. When several changes fall within one period,
  the last one wins. IDF updates a fixed duty the same way, without a wait
  (`ledc_update_duty`).
- **Shared timer.** Retuning a timer under an active channel would change its
  rate and the meaning of its duty, so it returns `Busy`. Stopped channels do
  not count: their pads no longer follow the channel.
- **Retune.** The first configuration after `init` applies at once. A later
  one waits for an overflow of the old configuration, and so do channels
  started after it: the first pulse can come one old period late. The timer
  reset does not commit the pending update on the ESP32-S31-Zero.
- **First pulse.** A pad first shows its channel's waveform at the next overflow
  of the timer, up to one period after `start`. The ESP32-S31-Zero shows this
  for every timer of both groups, with timer 0 (the reset selection) powered
  down or running slowly. Until then the pad shows the new idle level, which
  needs no overflow (TRM register LEDC_CHn_CONF0_REG).
- **Binding.** A channel stays bound to the timer of its first `start` until
  `deinit`, so no waveform ever moves between timers.
- **Stop.** Switching the pad to the GPIO does not depend on the timer. It can
  shorten the last pulse. The pad stays an output at the idle level (an
  open-drain pad needs a pull-up for a high one), and the caller may reuse it.
  Inside the group the channel keeps its old duty until the disable lands at
  the next overflow. The channel therefore stays powered, and a restart returns
  `Busy` until that has happened, to keep an old duty off the pad. The sign for
  it is the channel's duty-change-end flag. `stop` submits the disable, clears
  the flag and then submits the held duty again, so that the flag always sets
  once more (TRM §30.4.5). A held range lasts one period and ends at an overflow.
  An earlier `start` or `set_duty` can therefore set the flag only at an overflow
  after the clear, which has applied the disable too. This assumes that the
  disable has crossed to the timer clock before the clear: the TRM gives no time
  for the crossing and no status shows it. `stop` reads the register back first to
  add delay, and the `ledc_edges` check looks for an old duty after a stop.
  A restart is expected to succeed two periods after a stop.
- **Update bits.** `PARA_UP` and `TIMER_PARA_UP` are write-only and cleared by
  hardware, so there is no pending state to read.

Prior art: the C6/H2 driver (`ledc/esp32_c6.zig`) supplies the divider
arithmetic and the single held range. Its H2 path returns `Busy` until a duty
change completes because it also offers fades on the same channel; without
fades the S31 driver does not need that. Group ownership, the clock lease and
the memory power word follow [RMT](#rmt-step-5).

The `ledc_edges` board check drives one test pad from each group and receives
both pads through RMT RX. It checks high and low times with integer and
fractional dividers and with both groups running at different rates; a live
duty change and two changes in a row; sampled levels for duty zero and full,
at 20 bits too; `Busy` for retuning a used timer; a sibling that keeps running
while a channel on the same timer stops; both idle levels right after a stop;
a timer retuned while its channels are stopped, whose first pulse after the
wait must already have the new width and period; a restart at duty zero
after a stop at full duty, which is `Busy` at first and, retried at once, gives
no rising edge on the pad; many restarts at duty zero on a fast timer, each after
a duty change and a stop at varying delays, with no rising edge; repeated restarts
on a timer that rolls over within a few instructions; and one group released
while the other runs. It restores the pad configuration, routing and output
state. Host tests cover the rate and duty limits
(`s31_ledc_period_duty_boundaries`) and the admission rules
(`s31_ledc_shared_timer_busy`).

## PCNT (step 10a)

`hal.pcnt` on S31 is `pcnt.Group(.pcnt0)` / `Group(.pcnt1)`: stationary caller
storage that owns one group of four counting units. Each unit is a signed 16-bit
counter fed by two channels; a channel counts the edges of one signal, and a
second, optional control signal can invert or hold it. That covers pulse
counting, pulse and direction, and quadrature. There are no interrupts, step
events, external clear input, extended count or sleep support. The pure contract
(`pcnt/s31.zig`) holds the configuration checks and register words.

No operation has a completion: counting goes on until `stop`, and events are
latched for a poll. The driver therefore has no `poll`, `status` or `recover`
and no generation.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| group off | Gate as found | boot, `deinit` | `init` | foreground |
| group ready | Clocked; each unit is in its own phase below | `init` | `deinit` | foreground |
| group fault | Reset attempted but not confirmed by readback | failed `deinit` | repeated `deinit`; `init` returns `Busy` and every other entry `Unavailable` | foreground |
| unit unconfigured | Paused | `init`, configure timeout | `configure` | foreground |
| unit settling | Paused and unavailable | `configure` after validation | `configure` succeeds or times out | foreground |
| unit stopped | Paused, count kept | successful `configure`, `stop` | `start`, `configure` | core-0 caller |
| unit counting | Counts edges, latches events, returns to zero at a limit | `start` | `stop` | core-0 caller |

| Field | Writer | Reader | Guard |
| --- | --- | --- | --- |
| group owner slot, clock lease | `init`, `deinit` | every entry | core-0 critical section |
| phase of each unit | `configure`, `start`, `stop`, `deinit` | every unit entry, `deinit` | core-0 critical section |
| pause and clear bits of all units (one `CTRL` word) | `init`, `configure`, `start`, `stop`, `clear` | the same | core-0 critical section |
| count | hardware; `configure` and `clear` zero it | `count` | single-word read |
| event status and pending bit (`INT_RAW`) | hardware; `configure` and `take_event` acknowledge | `take_event` | core-0 critical section, order below |

| Event | Hardware latch | Seen by |
| --- | --- | --- |
| count equals a threshold | pending bit; status holds this event | `take_event` |
| count reaches a limit | the count returns to zero; pending bit; status holds the limit and zero | `take_event` |
| a counted edge brings the count to zero | pending bit; status holds zero | `take_event` |

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `init()` | `Busy` if the group has an owner or from an ISR | Leases the group gate (APB rate) and resets the group, which needs the only lease; a failure releases the lease and leaves the group without an owner; pauses all units and ends their reset-time clear |
| `configure(unit, Config)` | `Busy` while the unit counts or settles, from an ISR or with interrupts masked; `InvalidConfig` | Marks the unit settling; writes limits, thresholds, modes and filter; enables the limit and zero events, and writes both threshold enables, off for a threshold left out; routes the inputs and ties the unit's clear input low; waits for the filter to settle; clears the count and the pending event |
| `start(unit)` | `Unavailable` for an unconfigured or settling unit; otherwise idempotent | Clears the pause bit |
| `stop(unit)` | `Unavailable` for an unconfigured or settling unit; otherwise idempotent | Sets the pause bit; the count stays |
| `clear(unit)` | `Unavailable` for an unconfigured or settling unit | Pulses the unit's clear bit |
| `count(unit)` | `Unavailable` for an unconfigured or settling unit | Reads the counter |
| `take_event(unit)` | `Unavailable` for an unconfigured or settling unit | Returns null if the unit's `INT_RAW` bit is clear; otherwise writes only that bit to `INT_CLR`, then returns the threshold, limit and zero flags of the status word |
| `deinit()` | from an ISR `Busy`; on a handle that does not own the group, success without touching hardware; `Busy` while a unit counts or settles | Resets the group and releases the lease; `Busy` for another gate lease changes nothing; a failed reset readback keeps ownership and lease in `group fault` |

Every entry requires core 0. Except for the wait in `configure`, which runs with
interrupts enabled, each entry is one critical section without a wait, so
core-0 ISRs may call `start`, `stop`, `clear`, `count` and `take_event`. All
arguments are checked before the first register write. An entry other than `init`
and `deinit` on a handle that does not own its group returns `Unavailable`.

`Config` holds `low_limit`, `high_limit`, two optional thresholds, `filter_ns`
and two optional channels. A channel names its signal input, its action on each
edge (hold, increment, decrement), and optionally a control input with an action
for its high and low level (keep, invert, hold). An input is a pin and an invert
flag. The caller enables the pad's input and pulls. A pad that does not exist
or that USB still uses is a caller error and panics, as in every S31 driver,
before the first register write. The driver only routes the pad to the counter,
so a pad may drive and feed a counter at the same time. A channel left out holds
on both edges, and a control input left out keeps the action at both levels, so
a new configuration ends every earlier one.

Rules:

- **Limits.** `low_limit` is below zero and `high_limit` above it. At a limit the
  counter returns to zero (TRM §28.4.1), so `count` never shows the limit itself.
  New limits take effect when the counter reaches the old one or is cleared
  (TRM §28.4.3; `pcnt_ll.h`), so `configure` clears after it writes them.
- **Thresholds.** Each lies strictly between the limits. The two may be equal.
- **Latest event only.** On the ESP32-S31-Zero the status word holds the most
  recent event, not all events since the last acknowledgement: after a threshold
  and then a limit, the limit and zero flags show and the threshold is gone.
  `take_event` is therefore a snapshot of the latest event, not a record. The
  status keeps its value after the acknowledgement, so it counts only while the
  pending bit is set. This replaces the shared [watchpoint
  row](#events--phases): a pending event stays readable while the unit counts and
  after a stop, until `take_event`, `configure` or `deinit` drops it. Step events
  and `INT_ENA` stay off.
- **Event order.** Unlike the common rule, `take_event` acknowledges first and
  reads the status after. An event between the two is then reported at once and
  stays pending; in the other order it would go unreported. It can be reported
  twice.
- **Clear.** A clear raises no event, also from a nonzero count
  (ESP32-S31-Zero).
- **Filter.** `filter_ns` rounds up to APB cycles and must fit 10 bits; zero
  bypasses the filter. Shorter pulses are dropped on the unit's signal and
  control inputs alike (TRM §28.4.2). A steady level therefore passes the filter
  only after the filter time. With a filter, `configure` waits at least twice
  the filter time plus one microsecond before it clears, so that an input that idles high is not counted
  as an edge. On the ESP32-S31-Zero an input whose level differs from the
  filter's last one gave one phantom edge when the unit started well inside the
  filter time, and none from about one filter time on. The wait starts after the
  last routing write. It covers inputs that stay steady until `start`; a real
  edge during the wait is dropped or counted as the hardware sees it. It is a
  systimer wait with a poll limit between two critical sections. If the systimer
  fails, `configure` returns `Timeout` and the unit stays paused and
  unconfigured.
- **Clock.** The lease keeps the APB rate fixed while the group is owned, so the
  filter time holds.

Prior art: the C6/H2 driver (`pcnt.zig`) supplies the limit and threshold checks
and the pending-bit rule for the H2 status word. It has one channel per unit, no
control inputs and no owner. Group ownership, the lease and the fault phase
follow [LEDC](#ledc-step-9). ESP-IDF adds up limit crossings in its interrupt
handler for an extended count (`esp_driver_pcnt/src/pulse_cnt.c`); that needs an
interrupt with a bounded latency and is left out.

The `pcnt_edges` board check drives two test pads as GPIOs and feeds them back
into both groups. It checks counting in both directions; thresholds, both limits
and the events around them; stop, restart and clear; a control input that
inverts and one that holds; quadrature in both directions on two channels; a
second configuration without the control input and second channel; a pulse
shorter than the filter time and one longer; a filtered unit configured again on
an input with the opposite idle level, which must not count; refusals; and one
group released while the other counts. Host tests cover the configuration limits
(`s31_pcnt_limit_and_filter_boundaries`) and the register words
(`s31_pcnt_edge_control_and_watchpoints`).

## MCPWM (step 10b)

`hal.mcpwm` on S31 is `mcpwm.Group(.mcpwm0)` through `Group(.mcpwm3)`:
stationary caller storage that owns one group. A group has three PWM units and
three capture channels. Unit n is timer n with operator n, counting up, with
outputs A and B that share a period and have their own duties, and an optional
fault input. The capture channels share the group's free-running 32-bit capture
timer (MCPWM:34–43,645–651; TRM §§31.3.2–31.3.4). There are no interrupts, dead
time, carrier, synchronisation, up-down counting, cycle-by-cycle faults, events
to other peripherals or sleep support. The pure contract (`mcpwm/s31.zig`) holds
the configuration checks and register words.

A unit's timer runs from `configure` until the group is released. `start` and
`stop` only release and set the generator's force, which holds both outputs at
the idle level. So no call waits for the timer, a stop has no completion, and
the driver has no `poll`, `status` or `recover` and no generation.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| group off | Gates as found | boot, `deinit` | `init` | foreground |
| group ready | Clocked; capture timer running; each unit and channel is in its own phase below | `init` | `deinit` | foreground |
| group fault | Reset attempted but not confirmed by readback | failed `deinit` | repeated `deinit`; `init` returns `Busy` and every other entry `Unavailable` | foreground |
| unit unconfigured | Timer stopped, no pads | `init` | `configure` | foreground |
| unit stopped | Timer running, outputs forced idle | `configure`, `stop`, `clear_fault` | `start` | core-0 caller |
| unit running | Generator drives the outputs from the next zero of the timer on; the Start rule covers the first interval; a trip holds them idle | `start` | `stop`, `clear_fault` | core-0 caller |
| capture off, on | Channel disabled, or latching the selected edges | `configure_capture` | `configure_capture`, `deinit` | core-0 caller |

A trip is not a phase. The hardware brakes the outputs and sets the unit's
one-shot flag in `INT_RAW`; once the input is released, that flag is the record of the brake that the driver uses.

| Field | Writer | Reader | Guard |
| --- | --- | --- | --- |
| group owner slot, clock lease, saved clock word | `init`, `deinit` | every entry | core-0 critical section |
| phase, period, idle level, pads and failed clear of each unit | `configure`, `start`, `stop`, `clear_fault`, `deinit` | every unit entry, `configure` for pad conflicts in all groups | core-0 critical section |
| compare, load mode and force words of a unit | `configure`, `start`, `set_duty`, `stop`, `clear_fault` | hardware | core-0 critical section |
| one-shot flag of a unit (`INT_RAW`) | hardware sets; `configure` and `clear_fault` clear | `faulted`, `start` | exact-mask write to `INT_CLR`, order below |
| capture value, edge and flag | hardware; `configure_capture` and `read_capture` clear the flag | `read_capture` | core-0 critical section, order below |

| Event | Hardware latch | Seen by |
| --- | --- | --- |
| timer at zero | sets outputs with a duty above zero high; releases a queued force | not by software |
| timer at period | loads both compare values | not by software |
| fault input active | brakes both outputs at the idle level; one-shot flag | `faulted`, `start` |
| selected capture edge | value and edge replace the last ones; channel flag | `read_capture` |

| Entry | Admission | Hardware effect |
| --- | --- | --- |
| `init()` | `Busy` if the group has an owner or from an ISR | Leases the group (XTAL parent) and resets it, which needs the only lease; a failure releases the lease and leaves the group without an owner; saves the clock word and sets XTAL with divider one; enables shadow updates; starts the capture timer |
| `configure(unit, Config)` | `Busy` for a configured unit, an output pad that a configured unit of any group has, or from an ISR; `InvalidConfig`, also for one pad on both outputs | Binds the operator to its timer; writes divider, period and actions; forces both outputs idle; routes the output pads, sets their mux to the GPIO matrix and enables their outputs; with a fault input, routes it, sets the brake level, clears the one-shot flag and enables the detector; starts the timer |
| `start(unit, .{ a, b })` | `Unavailable` for an unconfigured unit; `Faulted` while the one-shot flag is set, the fault input is active or the last `clear_fault` failed, also for a running unit; `Busy` for a running one; `InvalidDuty`. A refusal changes nothing | Loads both duties immediately, sets later loads to the period event, queues the release of the force for the zero of the timer (Start rule) |
| `set_duty(unit, output, duty)` | `Unavailable` unless running; `InvalidDuty` | Writes the compare value; it loads at the next period event |
| `stop(unit)` | `Unavailable` for an unconfigured unit; otherwise idempotent | Forces both outputs idle at once, in one write, which also replaces a queued release |
| `faulted(unit)` | `Unavailable` for an unconfigured unit | True while the one-shot flag is set, the fault input is active or the last `clear_fault` failed |
| `clear_fault(unit)` | `Unavailable` for an unconfigured unit | Forces both outputs idle, so the unit is stopped whatever the result. Returns `Faulted` while the input is active; otherwise clears the flag, releases the brake and returns `Faulted` if the flag is set again or the input is active |
| `configure_capture(channel, ?Capture)` | `Unavailable` without a ready group | Disables the channel, routes the input, clears its flag, enables the selected edges; null leaves it off |
| `read_capture(channel)` | `Unavailable` for a channel that is off | Returns null if the flag is clear; otherwise the latest value and edge, or `Busy` while edges keep replacing them |
| `deinit()` | from an ISR `Busy`; on a handle that does not own the group, success without touching hardware; `Busy` while a unit runs | Hands the pads of configured units to the GPIO at their idle level, resets the group, restores the clock word and releases the lease; `Busy` for another gate lease changes nothing; a failed reset readback keeps ownership and lease in `group fault` |

Every entry requires core 0. Each is one critical section without a wait, so
core-0 ISRs may call every entry other than `init`, `configure` and `deinit`. All arguments are
checked before the first register write. An entry other than `init` and `deinit`
on a handle that does not own its group returns `Unavailable`.

`Config` holds the timer divider (1 to 256), the period in timer ticks (2 to
65535), the idle level, two optional output pads and an optional fault input: a
pin and its active level. The timer runs at 40 MHz divided by the divider. A
duty is in ticks, 0 to the period; in steady state 0 is constantly low and
the period constantly high. A capture setting is a pin and rising, falling or both edges. Capture
values count at 40 MHz. The caller enables an input pad and its pulls, and a pad may
drive an output and feed a capture channel at the same time. A pad that does not
exist or that USB still uses is a caller error and panics, as in every S31
driver, before the first register write.

Rules:

- **Configured once.** The divider loads only when a timer starts
  (TRM §31.3.2.3), and the timers do not stop, so a unit keeps its divider and
  period until the group is released.
- **Waveform.** The output goes high at zero and low at its compare value. A
  compare value of zero wins over the zero event, and one equal to the period
  never matches (TRM §31.3.3.1).
- **Duty loads at the period event.** With loads at zero, the change from a
  partial duty to zero gives a short stray pulse on the ESP32-S31-Zero: the
  output goes high before the new value is compared. A load one tick earlier
  avoids it. When a change from full to one tick less than full loads,
  the last tick of the period that is ending is already low. A change from one tick less than
  full, whose falling edge meets the load, keeps that edge (ESP32-S31-Zero).
- **Start.** Under the force, compare writes load at once and do not reach a
  pad. The force ends at a zero of the timer, and the waveform begins there with
  the new duties; an old duty cannot appear.
  The release also acts for as long as the timer stands at zero. A start in that
  tick is the one exception: it finds the zero event already past, and the outputs then keep the idle level
  until the generator's next event, which is a falling edge at the compare value
  or the next zero. So an output with duty zero and a high idle level stays
  high for up to one more period, and one with a low idle level begins one
  period later. No start gives an extra edge, whatever the phase and
  for periods down to two ticks (ESP32-S31-Zero). A `set_duty` right after
  `start` can already count for the first period.
- **No deadlines.** Unlike the common rule, `stop` and the group reset take no
  deadline: the force needs no wait, and the lease checks the reset by readback.
- **Stop.** The force reaches the pads at once and may cut the current pulse
  short. It works whether or not the timer runs (ESP32-S31-Zero).
- **Fault.** The brake needs no software and no timer event. It holds after the
  input goes inactive; `OST_ON` then reads zero although the outputs are still
  held, so the driver uses the one-shot flag, which stays set
  (ESP32-S31-Zero). The input must be active for two APB cycles and one group
  clock cycle (TRM §31.3.3.4). An input that is active when the detector is
  enabled trips at once.
- **Clear.** `clear_fault` checks the live input, then clears the flag, then the
  brake. A trip before the flag is cleared belongs to the fault being cleared.
  A later one sets the flag again, whether or not the brake still holds. An
  input that turns active between the check and the clear can lose its flag, so
  `clear_fault` looks at the live input again, and the unit stays faulted until a
  `clear_fault` succeeds. The idle force stays in place throughout, so
  only `start` drives the pads again. Nothing resumes by itself.
- **Pads.** A configured unit keeps its output pads until the group is released,
  also while stopped, since it holds them at the idle level.
  As in LEDC, the driver keeps the caller's drive strength, pulls and open-drain
  setting. On an open-drain pad every high level here, also the idle level,
  needs a pull-up.
- **Capture.** Unlike the common rule, `read_capture` clears the flag first, reads value and edge, and checks
  the flag again: an edge in between can pair the new edge bit with the old
  value (ESP32-S31-Zero). It then repeats, a fixed number of times; with edges
  faster than that it returns `Busy`, and the newest edge stays pending. Edges
  that nobody read are overwritten. The time between two values is their
  wrapping difference, valid for less than one full turn of the counter. The
  flag outlives a disable, so `configure_capture` clears it.
- **Clock.** The lease keeps both clock gates open while the group is owned. With
  the group clock off a trip does not reach the pads (ESP32-S31-Zero).

Not a safety function: the brake depends on this chip, its clock and its
configuration, and the driver makes no claim for motor protection.

Prior art: the C6/H2 driver (`hal/mcpwm.zig`) supplies the unit layout, the
up-count waveform and the period and duty checks; it has one timer, no owner,
capture or fault. Group ownership, the lease and the fault phase follow
[LEDC](#ledc-step-9) and [PCNT](#pcnt-step-10a). LEDC cannot force an output and
hands a stopped pad to the GPIO, so it must refuse an early restart; the force
here removes that case. ESP-IDF's recovery call checks `OST_ON`
(`esp_driver_mcpwm/src/mcpwm_oper.c:320–332`), which on this chip follows the
input, not the brake.

The `mcpwm_capture_fault` board check loops A and B of units in two groups into
capture channels and counts the edges of each output in its own PCNT unit, so that a
stray pulse that PCNT can resolve shows even if a capture misses it. The length of the first interval is measured apart from the count. It covers both idle levels; unequal duties, zero and full;
duty changes between zero, partial and full; a stop inside a pulse; a stop
right after a start; a restart with other duties, begun at different points of
the period and at its zero, also with a very short period; a trip while running and
while stopped, with the input held and released; the refusals of `start` and
`clear_fault`; a restart after a clear; capture edge selection; and a second
unit that keeps its timing throughout. Host tests cover the period and duty
limits (`s31_mcpwm_period_duty_boundaries`) and the register words
(`s31_mcpwm_force_brake_words`).

## ADC one-shot (step 11a)

`hal.adc` on S31 exposes a stationary caller-owned `adc.Controller` that owns
both SARs and their reference. `init` sets the block up and calibrates both
converters, `read` blocks for one single-ended conversion, and `deinit` powers
the block down. The driver polls. Scans and DMA are step 11b. Filters,
threshold monitors, differential input, ETM and sleep are left out.

| Phase | Hardware doing | Entered by | Left by | Transition owner |
| --- | --- | --- | --- | --- |
| off | Unowned | boot, successful teardown | `init` | foreground |
| busy | Setup, calibration, conversion, scan or teardown | `init`, `read`, `scan`, `deinit` | ready, fault or off on return | foreground |
| ready | Reference and both SARs powered, triggers off | Successful `init` or `read`, or a scan that returns with cleanup proven | `read`, `scan`, `deinit` | foreground |
| fault | No new conversions, ownership retained | Read timeout, scan fault, failed teardown | `deinit` only | foreground |

| Field | Writer | Reader | Guard |
| --- | --- | --- | --- |
| owner slot and phase | every entry | every entry | core-0 critical section |
| ADC registers, REGI2C ADC fields, gate and rate lease | `init`, `read`, `scan`, `deinit` | same entries | busy phase; REGI2C strobes also use the shared analog-bus helper |
| weights and voltage coefficients | `init` | `read`, `decode_scan_word` | immutable once ready |
| sample word and raw done bit | hardware, `trigger` clears done | `read`, `init` | one trigger outstanding |

| Event | Busy in `read` or `init` | Any other phase | Clear order |
| --- | --- | --- | --- |
| Selected SAR done | Take the low 17 bits of that SAR's word | A done bit from the last conversion may stay set; nothing reads it | Clear that SAR's raw bit with one exact write before START |
| Other SAR done | Ignored: only the selected SAR's bit is polled | Ignored | By that SAR's next trigger |
| Bound expires with done still clear | Turn the trigger off. `read` returns `Timeout` and leaves fault; `init` tears down and returns `Timeout`, or the teardown's error if that fails | — | The block reset in teardown |

| Entry | Admission | Effect |
| --- | --- | --- |
| `init()` | `Busy` if any controller owns the ADC | Claims the owner slot and exclusive lease, resets and sets up the block, calibrates both SARs and reads eFuse. Claim refusal unwinds without touching ADC registers. Later failures use [step 11b teardown](#adc-scan-step-11b). |
| `read(unit, channel)`, `scan`, `decode_scan_word` | ready only; unowned → `Unavailable`, busy → `Busy`, fault → `Faulted` | One conversion, finite capture or word decoding, respectively. Scan and decode follow [step 11b](#adc-scan-step-11b). |
| `deinit()` | unowned → success without hardware access; busy → `Busy`; ready or fault → run | Follow the [teardown in step 11b](#adc-scan-step-11b). |

Every entry calls `primary_guard.require_primary` first and returns `Busy` in an
ISR or with interrupts masked, before checking ownership. Guard phase changes
and single REGI2C transactions with short critical sections. Conversion,
reference startup and calibration run with interrupts enabled.

Rules:

- **Pads.** Channels 0–7 are GPIO42–49 on ADC1 and GPIO50–57 on ADC2. The caller
  configures the pad. The driver does not touch pads. TRM §§36.2.1 and 36.4.2.4,
  datasheet Table 2-7, `soc/esp32s31/include/soc/adc_channel.h:12–43`.
- **Range.** There is no attenuation parameter: the target's attenuation setter has
  no register effect. ADC:56–59,813–821.
- **Setup.** Mask ADC interrupts, turn off the timer, DMA and
  monitors, bypasses both filters, selects the internal reference and raw
  comparator output (`REF_SEL_IN`, `EN_RAW_DATA`) for both SARs, and leaves the reference and both SARs on
  until teardown or scan rearm. Reads need no save and restore.
  TRM §§36.3.2.3 and 36.6–36.8, ADC:535–614.
- **One trigger.** With continuous mode off, turn the peer's trigger off,
  select a pattern of one single-ended entry that advances on START, write the
  channel into that entry (channel 0 for calibration), select software mode, pulse the pattern-pointer
  clear, clear the selected done bit, write START, poll the raw done bit, read
  the word, turn the trigger off. No dummy conversion is needed after a channel or converter change.
  TRM §36.10, ADC:641–811, `esp_adc/adc_oneshot.c:236–252`.
- **Calibration.** Always part of `init`, by the ESP-IDF procedure: internal
  reference, bits 10 to 16 in order, both polarities, five passes, weights scaled
  by 10000. The passes reuse the same samples. `CAL_DONE` is clear while a
  SAR's samples are taken; after each SAR, the second included, both bit masks and the polarity
  are cleared and `CAL_DONE` is set, which reads then need. The driver takes 64
  samples per polarity where IDF takes 2048. That keeps `init` short and leaves
  more noise in the weights; the board check compares one reading
  across two calibrations. ADC:83–84,192–256,
  `esp_hal_ana_conv/esp32s31/adc_periph.c:24–43`,
  `esp_hal_ana_conv/adc_hal_sw_weight.c:13–18,49–150`.
- **Random numbers.** Leave the generator controls untouched. The port does not
  select SAR ADC as a noise source. TRM §§20.4–20.5, [TRNG contract](esp32-s31.md#trng).
- **Analog bus.** The REGI2C read-modify-write sequence that the PSRAM driver
  uses moves to one shared helper. Each ADC access goes through it and changes
  only the ADC's bits. One transaction is a critical section with bounded polls of
  the bus, as in the PSRAM driver, since another user could change the read mask or the command in
  between; this is the one masked wait here, an exception to
  [invariant 3](#invariants). The helper opens the bus gate, saves the read mask, and
  restores both before it leaves the section, also after a bus timeout. The ADC's own REGI2C fields (reference,
  raw output, calibration bits) keep their last value after `deinit`, as in IDF, and `init` sets them again.
- **Result.** `Sample` has `code`, the weighted sum floored at zero and rounded,
  and `millivolts`, which is null without usable eFuse data. The codes of even
  channels fall as the voltage rises, because those pads are the negative side;
  `millivolts` hides this. Odd channels use the P fit. Even channels use the N
  fit after mirroring codes below 2197 around 2197 and mapping others to 2197.
  The voltage is `(code * 4000 / 4393 - 2000 - B / 10000) / (K / 10000)` with one
  signed rounding at the end. K is the unsigned 11-bit field plus 8500, B is a
  sign and nine magnitude bits. Usable means a block 9 that is not read-protected, a version in `[2, 100)` and
  a nonzero field pair. `adc_hal_sw_weight.c:20–37`,
  `esp_adc/esp32s31/adc_cali_line_fitting.c:17–19,35–129`,
  `efuse/esp32s31/esp_efuse_rtc_calib.c:14–72`,
  `efuse/esp32s31/esp_efuse_table.csv:131–142,225–227,252–263`.

| Quantity | Value | Source |
| --- | --- | --- |
| Working clock | XTAL / 5 (`DIV_NUM = 4`), register clock enable in `CTRL_DATE` | TRM §36.2.2 and register 36.31, ADC:61–67,119–147,535–568 |
| Reference startup | Precharge 2 µs, power up 600 µs, settle 2 µs at setup after reset | ADC:577–614 |
| Conversion | `(8 + 2 + 1) × 24` working clocks with XPD/RSTB counts 8/2 | TRM §§36.5.2.1–36.5.2.2 |
| Bound per conversion | 1 ms of SYSTIMER, with a poll-count backstop. `Timeout` means that done is still clear on one more look after the bound, so preemption is not a timeout and a sample says nothing about when it was taken. A failed SYSTIMER read ends the wait early with the same last look | Driver policy, [shared timing](#timing-budget) |

Prior art: the result shape and optional eFuse voltage follow
`hal/adc/esp32_c6.zig`; the ownership slot and lease follow [PCNT](#pcnt-step-10a)
and `hal/clocks/esp32_s31.zig`. C6's ground-offset search does not apply.

Drive GPIO54 (ADC2 channel 4) high and low and use both internal pulls for a middle
level. Check code ordering and separation, fitted voltage when available and
repeatability after reinitialization. Check random-number reads before, during
and after ADC use. Host checks cover arithmetic and missing eFuse data.

## ADC scan (step 11b)

`Controller.scan(unit, channels, period_us, words, descriptors, timeout_us,
poll_limit)` captures one single-ended frame over LP AHB RX, repeating the
`[]const u3` pattern as needed. Use [step 11a](#adc-one-shot-step-11a) for pads,
admission and analog setup. Stay busy through cleanup.

- **Prepare.** Validate the bounds below and the DMA regions from
  [step 3](#axi-lp-ahb-and-attachments-step-3). Copy the pattern before filling
  descriptors. Claim `gdma.Channel(.lp_ahb, 0, .rx)` with `claim(null)` and attach
  `.{ .trigger = .adc, .direction = .rx }` as needed.
- **Drain.** The ADC's four-word FIFO can prefix the next frame with stale words
  even after ADC or DMA reset. With the timer and requests off, call
  `Channel.configure()`, set the EOF count to 65535, and pulse `DMA_EOF_NUM_CLR`
  high then low. Start RX into a driver-owned 16-word buffer with one descriptor in
  DMA SRAM, then enable requests. Wait 100 µs on SYSTIMER with an iteration backstop. Normal
  expiry includes an empty drain. Disable requests and finish RX cleanup before
  arming capture. Discard the scratch data. A failed wait is an arm error.
  TRM §36.8.
- **Arm.** Call `Channel.configure()`, then pulse `APB_ADC_RESET_FSM` and
  `DMA_EOF_NUM_CLR`, each high then low in IDF v6.1.1 order. Clearing the count prevents
  short frames after a stop before EOF. Pack four single-ended entries per register
  from the high end. Set `PATT_LEN` to length minus one, clear the pointer and
  select advance-on-completion. Select SCAN with `CONTINUE_MODE_EN = 0`,
  `CLK_POS_SEL = 1` and the peer OFF. Set the timer target and EOF count
  (`words.len`), call `Channel.start`, clear FIFO overflow by W1C, enable requests,
  then enable the timer. Each start loans its buffer and used descriptors on success.
  On an arm error restore both triggers to OFF; the result rule decides between
  ready and fault.
  TRM §§3.7.2,36.3–36.5,36.8, DMA-map:34,65, ADC:334–525,
  `esp_adc/adc_continuous.c:334–374`.
- **Capture.** Poll RX, then check status after an empty poll. Continue while
  service succeeds and RX is `.active` or `.draining`. On exit disable timer and
  requests, issue SAR STOP, select OFF and check SAR idle within its bound.
  Latch raw overflow before any clear or reset. Run RX cleanup even if SAR
  idle is unproven. TRM §§36.3.2.3,36.5.2.4,36.8,36.10.
- **RX cleanup.** With requests off, stop `.active`, `.draining` or `.stopping` RX
  under a fresh bound. A drain or capture that ends before EOF can leave OWNER
  set, so prove PARK after LINK_STOP, pulse the RX channel reset and verify reset
  and PARK in lieu of descriptor writeback. Recheck phase after a failed stop and use
  exclusive `Channel.recover` in `.fault`. In `.ready`, consume any pending terminal
  and keep the terminal for the accepted generation. A recovered terminal
  remains valid with OWNER set. Accept drain `.cancelled` or `.timeout` after the
  dwell and proven cleanup. Other outcomes are arm errors. TRM registers 3.63 and
  3.66.
- **Result.** Unproven joined idle or a missing terminal for an accepted start
  gives `CleanupFailed` in fault with the loan retained. Otherwise return any arm
  error. For capture, check in order for sticky `Overflow`, a service error, or a
  failed terminal (`Timeout` for `.timeout`, otherwise `Failed`). GDMA reports an
  EOF without exactly `4 * words.len` bytes as `.dma_fault`, unless the deadline
  has passed when it checks. Return `InvalidFrame`
  if the pattern or unit tags do not match. Every error invalidates the frame. Return the loan in ready after the checks.
- **Teardown.** Under the core-0 mask check the exclusive ADC lease, disable timer
  and requests, stop both SARs and reset ADC to power down and prove SAR idle.
  With interrupts enabled, run RX cleanup on a claimed channel, then
  `Channel.deinit`. If release fails in `.ready` with no unread terminal and PARK
  unproven, recover exclusively and retry release once. Release the ADC lease
  and owner, then return any retained loan. On failure keep unreleased resources
  and loans in fault for retry. TRM §§3.4,36.3.2.3,36.6–36.10.
- **Decode.** In each little-endian word, raw is [16:0], channel [20:17] and unit
  [21] (0 for ADC1, 1 for ADC2). Ignore [31:22] and reject channels above 7.
  `decode_scan_word` uses the tagged SAR's weights and fit from step 11a.
  TRM §36.8.2.3, ADC:202–215, `esp_hal_ana_conv/include/hal/adc_types.h:245–262`.

| Quantity | Bound | Source |
| --- | --- | --- |
| Pattern and frame | 1–16 entries, `1 <= N <= 65535`. Fit `4 * N` payload bytes and `12 * ceil(N / 1023)` descriptor bytes disjointly in DMA SRAM. | TRM §§36.4,36.8, step 3 |
| Timer | Integer `period_us` from 40 to 1023, `TIMER_TARGET = 4 * period_us` | Policy floor, TRM §§36.2.2,36.3.2.2,36.5.2, ADC:455–465 |
| Capture | `timeout_us > (N + 1) * period_us` plus headroom for descriptor fill, timer enable and DMA service. The budget starts in `Channel.start` before fill. Nonzero `poll_limit` covers both `poll` and `status`. | Step 3, `gdma/esp32_s31.zig` |
| Shutdown | Fresh driver-owned 1 ms bounds with iteration backstops for SAR idle and RX stop. | Driver policy |

## TWAI (step 12)

Every hardware entry calls `primary_guard.require_primary` first, then returns `Busy` if
`microzig.cpu.interrupt.dispatch_masked()` reports ISR or masked context. Next check the
stationary owner and phase using the [entry table](#twai-entries), then arguments and
any required budget before operation writes or FIFO reads. A non-owner gets `Unavailable`
except for `init` admission and `deinit` success without hardware access. The caller
serializes calls and lends unheld pads exclusively until the handle returns to `off`.
Each pad starts with its output disabled and with non-inverted OE if GPIO controls it.
Guard ownership and shared writes with short core-0 critical sections and wait unmasked.

Poll buffer 1 and the RX FIFO on either bank for classical CAN only. Foreground owns
the phase, TX reservation, RX alignment inhibit and recovery marker.
(S31 datasheet §4.2.2.9; TRM §5.3.5, Table 5.3-2.)

### Claim and setup

- Use `Instance(n).Controller` and the instance-zero `Controller` alias. `init` takes
  `self: *Controller` in caller storage initialized to `.{}`. Before claiming, return
  `InvalidConfig` for bad timing, filters or pads. Require one unwired shared TX/RX
  pad for `.self_test` feedback and distinct pads in the other modes. Check bondedness,
  USB ownership and pulls with the effective USB pin swap, using the predicates in
  `require_pin` and `assert_usb_disabled` as fallible checks. Return `Busy` for a bank
  owner or a pad held by the other TWAI instance.
  (S31 datasheet §§2.3.4–2.3.5, `hal/gpio/esp32_s31.zig`.)
- Hold one guard from the conflict checks through the first setup write. Check the
  budget before claiming because the first lease can open the gates. Use
  `PeripheralLease.claim` for `.twai0` or `.twai1` with `.xtal`. Claim may share the
  gate and can return `Busy`, `ClockUpdateTimeout`, `UnsupportedRate` or
  `ReadbackFailed`. A failed first gate readback attempts to close
  its newly opened gates without verifying rollback. After claim, `check_reset` checks
  membership (`Unavailable` if missing) and sole ownership (`Busy` if shared). Check
  `config.timing.source_hz` against `lease.rate_hz` (`UnsupportedRate` on mismatch).
  `readback` checks membership, gate bits and reset deassertion. Map false to
  `ReadbackFailed`.
  Save the fields named in [release](#twai-cleanup) and recheck the budget before
  publishing the bank and pad reservations. A refusal before setup drops only the
  provisional lease via `deinit` and returns the original error in `off`.
  (`hal/clocks/esp32_s31.zig`; [PCNT](#pcnt-step-10a) and [MCPWM](#mcpwm-step-10b).)
- Start setup with the selected bank's lease `reset` and verify `readback` before bank
  access. Require ENA and DOR clear and a nonzero `TXT_BUFFER_COUNT`, or unwind with
  `ReadbackFailed`. Recheck the budget before programming the bank.
  Use generated `Mmio` and add buffer 1 at `0x100` in `patches/esp32_s31.zon`.
  While disabled, select XTAL (mux 0) and PMU control with RAM low-power enable clear.
  Program `BTR`, the operating mode and filters, set `RXBAM` and `TBFBO`, and clear
  FDE, time-triggered TX and the retransmission limit.
  Disable controller and timer interrupt enables and clear stale flags. Recheck the
  budget before routing and again before setting ENA. The guarded routing step
  records whether the routes were installed before it releases the guard. After
  setting ENA, require a post-write sample with ENA set and BOF clear in budget.
  Any failure from the reset write onward enters `fault` and uses
  [cleanup and release](#twai-cleanup).
  (TWAI:57–72,135–202; TWAI-FD:101–190,254–317,657–660;
  IDF `twaifd_struct.h`, `twaifd_dev_t.txt_mem_cell`.)
- Under the guard, clear GPIO OE on each pad with `set_output_enabled` and preload
  the TX latch high with `put`. Stage each pad's non-inverted GPIO output route with
  non-inverted, GPIO-controlled OE via `set_output_signal`. Set TX push-pull with
  `set_open_drain`, then use `set_mux` for the active HP GPIO matrix mux, including
  the LP-to-HP handoff on GPIO0–7. Enable input on RX, disable input on a distinct
  TX pad and disable input filters. Use a pull-up on the shared pad and disable
  both pulls on distinct pads. Route non-inverted RX with `set_input_signal`.
  Use BMM+ROM with GPIO TX held recessive in `.listen_only`. In `.normal` and
  `.self_test`, select non-inverted TWAI TX with the same OE control. Enable GPIO
  OE on TX last. Self-test uses STM for ACK bypass and ILBP for self-reception.
  (Matrix:172–179; TWAI-FD:124–149; `hal/gpio/esp32_s31.zig`;
  IDF S31 `io_mux_reg.h`, `lp_system_reg.h` and `gpio_ll.h`.)
- Keep AFM enabled. Accept-all uses A with a zero mask and both classical formats.
  `Filter.standard`, `Filter.extended` and `Filter.dual_standard` use format-specific
  enables and A or A/B. A set mask bit compares an ID bit, at 28:18 for standard
  and 28:0 for extended. Both data and RTR can pass. Disable unused filters and both
  FD classes. Filtering applies to self-reception, so use FIFO occupancy to check
  delivery. (TWAI-FD:192–206,492–645; TWAI-FD-reg `FILTER_A_MASK`, `FILTER_A_VAL`,
  `FILTER_CONTROL_FILTER_STATUS`; S31-Zero TWAI filter probe.)

### TWAI budgets

Use the bounded SYSTIMER unit 0 clock of PCNT and ADC one-shot. Take the extended
tick sample in a short critical section with
`systimer.Unit.unit0.try_read_extended_masked(null, &ticks)`. Interpret the absolute
`Deadline` in boot microseconds.
Reject `Deadline.no_deadline` as `InvalidDeadline` before sampling. If the deadline
is at or before the sampled boot microsecond, return `Timeout` before subtraction.
Pass the remaining whole microseconds and the sample rounded down to its microsecond
boundary (low 52 bits) to `hal/gdma/s31.zig`'s `Budget.init` using
`systimer.ticks_per_us()`. An unrepresentable span is `InvalidDeadline`. Subsequent
checks use `systimer.unit(0).try_read()` and `Budget.expired`. Expiry, snapshot failure
or poll exhaustion gives `Timeout`. Use one budget per composed call, with one poll
per budgeted tick capped at `maxInt(u32)`.
See the [shared clock contract](esp-shared-registers.md#timing-budget).

### TWAI TX

For one admission attempt, return `Busy` if the slot is reserved. Require a valid
frame with `self_receive` set exactly in `.self_test` or return `InvalidFrame`.
Check enabled BOF and any supplied budget before changing the buffer. For a retired
terminal, issue `TXB1 | TXCE` once from the observed terminal state to prevent
replay. Require the empty state before writing frame words. If empty is unproved on
readback, record the pending proof and return `Busy` without reserving. A later
attempt checks for empty without repeating the command and clears the marker once
empty is observed.

Write six aligned 32-bit words in order. Word 0 is format, word 1 is identifier,
words 2 and 3 are zero timestamp words, and words 4 and 5 are little-endian payload.
Zero unused payload bytes, including both payload words for RTR. Record the
`TX_FR_CTR` baseline. Order the writes, recheck the budget when supplied and enabled
BOF, then reserve and write `TXB1 | TXCR`. At that write the frame is accepted and
the caller can reuse it. Observe immediately and cache any terminal for collection.
(TWAI-FD:657–724,819–855; TWAI-FD-reg `TX_COMMAND_TXTB_INFO`, `TX_FR_CTR`;
IDF S31 `twaifd_struct.h`, `twaifd_frame_buffer_t`; S31-Zero TWAI command probe.)

For a live reservation, observation reads `TX_STATUS.TXTB0_STATE` then enabled BOF
and updates the bus phase. If BOF is set and the first status is live, reread TX
status and use the second sample. Observation never writes a command. Commands and
W1C writes use exact masks. (TWAI-FD:254–265,280–317; TWAI-FD-reg `TX_STATUS`,
`MODE_SETTINGS.TBFBO`.)

| Observed status and enabled BOF | Result | Reservation and next state |
| --- | --- | --- |
| Ready or transmitting | `Pending` | Live |
| Abort in progress, either BOF | `Pending` | Live with abort requested |
| TX OK, either BOF | Success | Latch terminal. Keep the reconciled bus phase |
| TX failed, BOF clear | `TxFailed` | Latch terminal. Keep the reconciled bus phase |
| TX failed, BOF set | Read `TX_FR_CTR` after status and BOF. Success if different from baseline, else `BusOff` | Latch terminal in `bus_off` |
| TX aborted, either BOF | `Aborted` | Latch terminal. Keep the reconciled bus phase |
| Any other status after the ready command, including empty | `Failed`, transfer outcome unknown | Latch terminal and enter `fault` |

Only poll or wait collects a latched terminal, clearing the reservation exactly once.
Without a reservation, poll, wait and abort return `NotTransmitting` in `running`,
`bus_off` and `recovering`. An abort request leaves the reservation in place and
succeeds if already requested or if a terminal is cached.

The abort request is the sole writer of `TXB1 | TXCA`. After observation it writes
only for a ready or transmitting slot with no previous request, then records the
request. Explicit abort preflights a fixed 1 ms SYSTIMER budget. Wait preflights
its caller budget before observation. After successful preflight, wait may request
one abort for enabled BOF with TX still live, or for a live TX when the wait budget
runs out. The preflight of composed `transmit` covers the same one abort even if
its budget expires immediately after the ready command. A standalone wait that
fails preflight leaves the reservation untouched.

Wait observes and checks the budget before collecting. On expiry after preflight
it returns `Timeout` with the reservation still collectable, including a terminal
already cached. Composed `transmit` reports this post-admission timeout as
`TransmitPending`, which requires a later poll or wait. A `Timeout` from
`transmit` leaves no new reservation.

### TWAI RX

`receive` returns a frame by value. Use aligned 32-bit `RX_DATA` reads with RXBAM
(TWAI-FD:182–190,753–808,865–898; TWAI-FD-reg `STATUS.DOR`, `RX_STATUS_RX_SETTINGS`,
`RX_DATA`; IDF `twaifd_frame_buffer_t`).

1. On each attempt reconcile enabled BOF, then check alignment inhibit or `RXMOF`,
   then DOR. Return respectively `BusOff`, `AlignmentLost` (set alignment inhibit),
   or `Overrun`, with zero words consumed. DOR can persist with an empty FIFO.
2. Check `RXFRC` and the budget immediately before the first word. If the budget fails,
   return `Timeout` with zero words consumed. With no frame, repeat from item 1.
3. Read the format word. Follow `RWCNT` only from 3 to 19, reading the remaining
   words while `RXMOF` indicates the same record and requiring it clear at the end.
   An impossible count or failed boundary proof sets alignment inhibit and returns
   `AlignmentLost` after consuming an unproved partial record. Once the first word
   is read, finish this bounded read and proof even if the budget expires.
4. With one complete record consumed, return the first applicable outcome: `Overrun`
   for post-read DOR, `InvalidFrame` for a count inconsistent with DLC and RTR or a
   record with FD/BRS flags, then `BusOff` for enabled BOF, otherwise the frame.
   Sample DOR and update the bus phase even if parsing fails. Classical counts are
   3 following words for RTR or zero bytes, 4 for 1–4 bytes, and 5 for 5–8 bytes.
   Those counts include the
   identifier and two timestamp words. Preserve the raw DLC, copy only the logical
   payload, and zero-fill the remainder. Classical IDs are 11 or 29 bits, data carries
   `min(dlc, 8)` bytes and RTR carries none.
   ([ESP32-C6 TRM §§33.2.2.1, 33.4.4.2–33.4.4.4](https://documentation.espressif.com/esp32-c6_technical_reference_manual_en.pdf#page=1065).)

After entry checks, `clear_receive()` writes `COMMAND.RRB` alone once, reads
`RX_STATUS_RX_SETTINGS` once and discards the value, clears alignment inhibit and
returns success. `RRB` is write-only and resets the FIFO pointers and clears DOR
(TWAI-FD-reg `COMMAND.RRB`, `STATUS.DOR`). A frame being received during the flush
can be lost. The next receive reports any fresh overrun as usual.

### TWAI cleanup

For stop, deinit from fault and failed-init cleanup, the caller deadline governs
admission only. Failed init has already passed admission if setup began. Use a
driver-owned 1 ms SYSTIMER allowance for the first cleanup attempt and a fresh 1 ms
allowance for the single reset attempt, each with the poll limit above.

1. Stopped release goes directly to item 4 without a budget check. For release
   from fault, verify the owner, pad reservations and saved settings under the guard.
   Check `lease.check_reset` and `lease.readback`. Propagate `Busy` or `Unavailable`
   from lease admission and return `ReadbackFailed` for false gate readback. A refusal
   leaves the phase and claims intact. Check the caller budget for fault teardown
   before entering item 2 unless unwinding a failed init.
2. Check `lease.readback` before bank access. Check any outstanding TX empty proof
   and go to item 3 if it fails. Check the fixed budget before clearing ENA if set.
   Require ENA clear on readback and all implemented TX slots empty. If DOR is set,
   check the remaining fixed budget and write `COMMAND.RRB` alone once. Read RX
   status and require RX empty and aligned and DOR clear.
   Check the fixed budget before accepting the proof and clearing stale controller
   and timer flags, including DOI after DOR clears. For installed routes, preload
   the GPIO TX latch high with `put` before handing TX to the non-inverted GPIO
   output with non-inverted GPIO OE. Tie RX to recessive with `set_input_constant`.
   (TWAI-FD:109–121,306–317; TWAI-FD-reg `COMMAND.RRB`, `STATUS.DOR`,
   `INT_STAT.DOI_INT_ST`, `TIMER_INT_CLR`; S31-Zero TWAI disable probe.)
3. On failure of item 2, start the fresh allowance. Under the guard, check
   `lease.check_reset` and the fixed budget before one bank `reset`. Hand off any
   installed routes to recessive GPIO TX and constant RX before resetting. Verify
   `lease.readback`, discard the pre-reset command markers and repeat item 2 within
   the same fresh bound. A refused reset or failed proof returns `CleanupFailed`
   in `fault` with claims retained.
4. After a successful proof, clear alignment inhibit and the command markers.
   Stop returns in `stopped`. For release, check the item 1 preflight under the
   guard without a budget check. Keep the guard and lease through restore and unlink.
   Restore saved clock source and RAM control fields. For installed routes, disable
   GPIO OE, then restore the saved RX selector, latches, drive mode and muxes,
   including changed `LP_SYS.PADCTRL.PAD_MUX_SEL`
   bits for GPIO0–7. Restore the output matrix words with `set_output_routing`,
   then restore GPIO OE last. Call `lease.deinit`, clear the reservations and owner,
   and reset the handle to `.{}`. Lease teardown
   silently succeeds for a missing member and closes only its originally opened gates
   on last release. (See `hal/clocks/esp32_s31.zig` and `hal/gpio/esp32_s31.zig`.)

Once setup begins, a failed init returns its original error in `off` if cleanup and
release succeed. If either fails, return that error in `fault` with the claims
retained so `deinit` can retry.

### TWAI entries

For an owner in `running`, `bus_off` or `recovering`, each entry except `init` samples
`EWL_ERP_FAULT_STATE.BOF` qualified by ENA before choosing its row outcome. Enabled BOF
moves `running` to `bus_off`. BOF clear with ENA set moves `recovering` to `running`
and clears the marker. Disable also sets BOF (TWAI-FD:109–121).

| Entry | Off / stopped | Running | Bus-off / recovering | Fault |
| --- | --- | --- | --- | --- |
| `init(self, config, deadline)` | Off → [claim and join](#claim-and-setup), then running. A failed unwind with retained claims leaves `fault`. Stopped → `Busy` | `Busy` | `Busy` | `Busy` |
| `start_transmit(frame, self_receive)` | `Unavailable` | `ListenOnly` in listen-only. Otherwise [TX admission](#twai-tx). The ready command commits success and reserves one result for poll or wait. An error leaves no new reservation | `BusOff` | `Failed` |
| `transmit(frame, self_receive, deadline)` | `Unavailable` | Same admission as start. After the ready command, enter wait with the same budget, including for a result already cached | `BusOff` | `Failed` |
| `poll_transmit()`, `wait_transmit(deadline)`, `abort_transmit()` | `Unavailable` | [TX observation and result handling](#twai-tx) | Same | A cached terminal uses the same rules without bank access. Otherwise `Failed` |
| `receive(deadline)`, `clear_receive()` | `Unavailable` | [RX rules](#twai-rx), independent of TX. The deadline applies only to `receive` | `BusOff` | `Failed` |
| `error_counters()` | `Unavailable` | Read both 9-bit counters together. Return `tx`, `rx` and enabled `bus_off` (TWAI-FD-reg `REC_TEC`, `EWL_ERP_FAULT_STATE`) | Same | `Failed` |
| `recover(deadline)` | `Unavailable` | Success with no effect or budget check | Reconcile TX, then `Busy` if reserved. Check budget. With ENA set and BOF still set, write `ERCRST` alone and mark `recovering`, or resume waiting if already requested. Require a fresh sample of ENA set and BOF clear within budget. Timeout after the write keeps the marker and claims. Preserve FIFO and RX health | `Failed` |
| `stop(deadline)` | Off → `Unavailable`. Stopped → success | Observe TX, then `Busy` if reserved. Check budget and sole lease ownership under the guard before [cleanup](#twai-cleanup) without release. A refusal retains the phase and claims | Same | `Failed` |
| `deinit(deadline)` | Off → success. Stopped → [release](#twai-cleanup) | `Busy` | `Busy` | `Busy` if a terminal is reserved. Otherwise [cleanup and release](#twai-cleanup) |

### TWAI quantities

| Quantity | Value and source |
| --- | --- |
| Nominal timing | `Tq = BRP / lease.rate_hz`, `N = 1 + PROP + PH1 + PH2`, rate `lease.rate_hz / (BRP * N)`, sample point `(1 + PROP + PH1) / N`. Require BRP 1–255, PROP 0–127, PH1 and PH2 1–63, and SJW 1–31 and no greater than either phase (TWAI-FD-reg `BTR`; TWAI-FD:17–31,319–336) |
| Presets | `Timing` holds actual `BTR` values (BRP, PROP, PH1, PH2 and SJW) and `source_hz`. `Timing.init(source_hz, bitrate)` requires exact divisibility and field fit. Use 20 Tq at 80% or 16 Tq at 81.25%, SJW 1 Tq and IDF's three-quarter PH1 split (TWAI-FD:319–336; IDF `esp_driver_twai/esp_twai.c`:46–58; `hal/twai.zig` for preset API) |
| RX at 1 Mbit/s | 128 words, up to 6 per classical record, at least 47 bit times between frame completions including intermission. With a frame in flight, the conservative service bound from empty is `(floor(128 / 6) - 1) × 47 µs = 940 µs`. Target visits at most 800 µs apart and drains under 47 µs per record. Interleave nonblocking TX with RX service (S31 datasheet §4.2.2.9; ESP32-C6 TRM §§33.2.2.1, 33.2.2.3) |
| Join and recovery | Join takes 11 consecutive recessive bits. `ERCRST` reintegrates after 128 occurrences of 11 consecutive recessive bits and resets TEC/REC. Budget at least 1408 bit times for reintegration on an idle bus (TWAI-FD:109–121; TWAI-FD-reg `COMMAND.ERCRST`) |

### TWAI checks

- Host fixtures cover timing, identifier masks, TX word layout, RX boundaries,
  defensive FD/BRS parsing, immediate TX results and the budget arithmetic. The
  board check passes expired deadlines and compares the clock, pad and TX state. Check ownership after every refused claim and failed cleanup.
- Exercise both banks for loopback, abort, reuse and reset isolation while the peer
  transmits. Through the public API, clear clean RX, queued frames, overrun and a
  partial record. Check for stale or damaged records when reception overlaps the
  flush, then verify intact subsequent frames and fresh overrun reporting. A live
  TX must retain its collectable result. Check restoration of LP mux and released
  peripheral-controlled OE settings.
- Refuse release during failed-init unwind and verify that `deinit` can retry from
  `fault` and release the retained claims once the refusal is removed.
- On a terminated bus with an ACK-capable peer, check timing, arbitration, listen-only
  RX, electrical handoff, completion across bus-off and reintegration without replay.
  Check on-wire FD behavior separately from API delivery and confirm no FD delivery.
  Exercise the service target with both banks under representative load.

## I2S (step 13)

Blocking Philips stereo on core 0 in TX, RX or duplex. `Instance(n).Port(channel)`
selects the instance and a private HP AHB pair. `Port(channel)` aliases I2S0.
Use stream 0 in both directions (`.i2s0_ch0` or `.i2s1_ch0`, DMA-map:12–19,45–52).
Keep the C6 `SampleBits` and pin/divider fields. `i2s.Transfer` takes the caller's
optional TX/RX byte slices and descriptor storage for each used direction.

### Entry and admission

Use the primary-core guard. Foreground owns every transition. Reject ISR,
masked or reentrant calls with `Busy`, including calls during setup, active and
cleanup. Guard ownership and shared register writes. Poll with interrupts enabled.

`init()` starts in off and reserves the instance slot, then claims its
`clocks.PeripheralLease` with `.xtal` and claims the private pair from step 3.
The instance slot allows one handle per instance. As with every driver here, the
application must not claim the peripheral lease of an instance that a handle owns.
An ordinary refusal unwinds in reverse order.
`init()` in ready returns `Busy`. `transfer(config, buffers, timeout_us)` in off
returns `Unavailable`. `deinit()` in off succeeds. Ready deinit prechecks the
pair owners and idle baseline, then releases the pair, calls
`PeripheralLease.deinit` and frees the instance slot under the guard. All three
entries in fault return `Fault`.

In ready, validate at least one direction, a data pin and nonempty whole-frame
buffer that fits one descriptor per used direction, equal frame counts in
duplex, and disjoint word-aligned DMA SRAM buffers and descriptor storage
(step 3). Preflight both used arms before
publishing either descriptor. BCK and WS are distinct and cannot alias SD. TX SD
and RX SD may share a pad.

The caller lends released pads with pad hold off. BCK needs a pull-down, internal or
on the board, that holds it low with the receiver attached whenever the driver's
output is off, so that the receiver sees no extra clock edge. Before claiming them, use the S31 GPIO HAL
predicates behind `require_pin` and `assert_usb_disabled` as non-panicking checks
for bonding, USB ownership and swap-aware pulls on GPIO33/34 (Datasheet §2.3.4
and IDF S31 `gpio_ll.h`). Require the effective mux on the HP GPIO matrix, GPIO-controlled non-inverted
OE and output enable clear. Save output routing with `Pin.get_output_routing`
and save the output pads' `PAD_DRIVER` and `FUN_DRV`, plus RX SD's input enable
and matrix selector. In setup, set push-pull and the output drive strength
(`.@"20mA"`) with `Pin.set_open_drain` and `Pin.set_drive_strength`. Enable RX SD
with `Pin.set_input_enabled`, including on a shared SD pad. Keep GPIO-controlled
non-inverted OE throughout the loan
(IDF S31 `gpio_ll.h:330–349,453–470,552–571,650–670`).

Keep the handle stationary for its entire claim. The caller must keep the
handle, pads, buffers and descriptor storage valid through the blocking call
and until chip reset if retained in fault. The [exit table](#exits) governs
when loans come back.

### Transfer

Check the minimum timeout and reject a shorter or unrepresentable deadline
with `InvalidDeadline`. Under the guard, check reset admission with
`PeripheralLease.check_reset`. A competing lease returns `Busy` before any
hardware write. After that check, take the initial SYSTIMER sample, then take
the loans and enter setup. Keep the guard through the setup reset pulse.
Use bounded SYSTIMER snapshots throughout, with no synthetic time fallback.

Save both core-clock banks and `FORCE_NORST`, enable XTAL in both banks and clear
`FORCE_NORST`. Prove the instance reset as in cleanup, then program format,
dividers and routes with outputs isolated. With START clear, pulse used unit and
FIFO resets, disable IRQ delivery, set used UPDATE strobes and wait for them to
clear, then clear stale flags by exact W1C (TRM §27.5.6, I2S:116–200,299–335).

Use one observation deadline from the initial sample. Spend one iteration of
the saturating `400 * timeout_us` backstop on each UPDATE or active poll.
Check the clock and remaining budget at the start of each poll and immediately
before each arm commit and before enabling outputs and issuing START. Keep the
last checks and their writes together under the guard, using the bounded
`systimer.Unit.try_read` snapshot. Arm RX before TX and
record each commit. After all arms, enable routed outputs and set the used
STARTs, RX before TX, entering active. A failed time sample is
`SystimerUnavailable`. Expiry or exhausted iterations gives `Timeout`.

In active, read the used DMA raw status and I2S raw status. Decode DMA errors
with `gdma/s31.zig:interrupt_snapshot` as `DmaFault`. With RX in use, `RX_DONE`
means `RxFifoFull`. Ignore hung and sync flags (TRM §§27.7–27.8). Judge each
direction as soon as its own evidence is complete.

- After RX successful EOF and PARK, fence and read the descriptor through a
  volatile access. With ownership returned, wrong writeback length is `DmaFault`.
- Fresh `TX_DONE` and TX idle allow the wire-count check immediately. A mismatch
  is `Underrun`, even if DMA or RX is still pending. TX success also requires
  total EOF, PARK and descriptor ownership returned, checked with a memory
  fence and volatile owner read.

End the poll loop at the first observed failure or when all used directions have
passed. After gathering that result, sample time once more before accepting it.
A failed sample or expiry selects the corresponding time error before the
provisional result is accepted. The deadline governs the observation, with
cleanup status checked separately.

### Cleanup

After a proved setup reset, enter cleanup on every exit from setup or active
and run this list once. The first failed proof ends the sequence and takes the
fault exit ahead of every other result. Outputs stay isolated. The same rule
applies to the setup reset, the claim baseline and the ready release proof.
Attempt no later step.

1. Isolate outputs with `Pin.set_output_enabled(false)`.
2. Clear both I2S START bits.
3. Under the guard, check reset admission and capture I2S raw status. With both
   XTAL clocks enabled and `FORCE_NORST` clear, prove the instance reset and
   verify both units' START and UPDATE bits clear (TRM §27.5.6).
4. Quiesce the committed arms as in [GDMA step 3](#axi-lp-ahb-and-attachments-step-3),
   including hardware selector disconnect. An uncommitted direction remains
   in the claim baseline.
5. Restore saved clocks and `FORCE_NORST`, pad routing, drive mode, drive
   strength, RX input enable and selector with output enables clear.

For setup and cleanup, use the lease's reset check and guarded APB reset
binding (`clocks/esp32_s31.zig:peripheral_gate`, I2S:115–147). Read back the
asserted bit after writing it. Attempt deassertion even if assertion was
unproved, and read back the cleared bit. Require `PeripheralLease.readback`
for the APB gate and reset. Apply the same two-phase proof to first-user GDMA
block reset and the claim baseline, with one read per check under the guard.
In quiesce, allow up to 2048 reads per PARK or channel reset phase outside the
guard, on bounds independent of the transfer budget.

Decode the captured I2S and DMA raw errors as in active. They can defeat
provisional success but preserve a failure already selected. If several
errors arrive together, the choice among them is unspecified. The checked
channel reset and PARK end DMA ownership even if the descriptor owner bit
stayed set on an aborted transfer.

On the ESP32-S31-Zero at 2.5 MHz BCK, the stop sequence with selector disconnect
showed no writes to refilled payloads, guards or descriptors and no edges after
pad-counter clear. The refill preceded disconnect. The reset-to-refill interval
and edges before counter clear were outside observation, and the final raw
sample followed event clear.

### Exits

Instance claims comprise the slot, clock lease and private pair, including
software route reservations. RX data is undefined on transfer error.

| Exit | Result | What is still owned | Next phase |
| --- | --- | --- | --- |
| Ordinary init refusal, after rollback | Admission error | Nothing | Off |
| Init baseline proved | Success | Instance claims | Ready |
| Transfer refused before setup | Admission error | Instance claims, caller retains all proposed loans | Ready |
| Cleanup proved after provisional success and clean captured status | RX byte count (zero for TX-only) | Instance claims, loans returned | Ready |
| Cleanup proved after setup, active or captured error, including UPDATE expiry | Selected error | Instance claims, loans returned | Ready |
| Ready deinit proof passed and release committed | Success | Nothing | Off |
| Init, ready release or a transfer's DMA preflight proof failed | `Fault` | All claims acquired so far, including an acquired first-user GDMA gate held by the bus owner. No transfer loan | Fault until chip reset |
| Setup reset or cleanup proof failed | `Fault` | Instance claims, reserved pads with outputs isolated, buffers and descriptors | Fault until chip reset |

### I2S quantities

- Use two Philips slots, left then right, samples little-endian in memory and MSB
  first on the wire, WS low for left, one-BCK shift and widths encoded minus one.
  TX drives BCK/WS when used. Duplex uses `SIG_LOOPBACK` and RX slave with matched
  dividers. RX-only drives BCK/WS from RX. Bypass PCM and RX recombination and use
  RX GDMA interface 0 (TRM §§27.5.1–27.5.5, I2S:343–425,1483–1488, Matrix:64–87).
- A frame is 4 bytes/32 BCK at 16 bits or 8 bytes/64 BCK at 32 bits. One 12-byte,
  4-byte-aligned AHB descriptor per direction fits 4092 or 4088 whole-frame bytes,
  respectively (TRM §§3.4.1,27.5.1–27.5.4).
- Set `RX_STOP_MODE=1`, `RX_DONE_MODE=0` and `RX_EOF_NUM=rx.len` in bytes.
  Set `TX_STOP_EN`, disable auto-supplementation and reset both TX counters.
  At TX wire end, require `TX_FIFO_CNT = 2 * frames` and
  `TX_BCK_CNT = 2 * slot_bits * frames + 1`, or report `Underrun`.
  The RX byte count and TX counter convention follow S31-Zero measurements
  (TRM §§27.5.3.3,27.7–27.8 and I2S:800–807).
- Core = XTAL / (N + b/a), BCK = core / B, WS = BCK / (2 × slot bits).
  Use N=2–255 (default 5), with optional reduced 0 < b < a ≤ 511.
  Store B−1 for B=3–64 simplex or 8–64 duplex (default 8), allowing at least
  eight core cycles per RX slave BCK. For setup and restore, stage N=2, write
  integer defaults, then target YN1/Z/Y/X and final N. Restore saved clock
  sources and gates last (TRM §27.5.5, I2S:506–665).
- The minimum `timeout_us` is the wire time rounded up to microseconds, plus
  100 µs for setup and 100 µs for observation. These are admission allowances.
  Use `2 * slot_bits * frames` payload clocks plus two boundary clocks for
  RX-only or one when TX drives BCK, as observed on the S31-Zero. For `C` total
  clocks and leased XTAL frequency `F` in Hz, round up
  `C * B * (N * a + b) * 1_000_000 / (a * F)` with checked integer arithmetic.
  Use `a=1, b=0` in integer mode.

## Evidence

Host tests cover state transitions, arithmetic and register words. The
`selftest_s31` checks below, planned ones included, target the **Waveshare
ESP32-S31-Zero**; the PR that adds a check states its board evidence. The checks
are additive;
each records a bounded result and restores pins/routes/leases, including after
failure. Leave the existing phase-1/2/3 checks intact. A test cannot pass because
it timed out or because an unsupported case was silently skipped.

The GPIO matrix is pad-input based: an output signal number is not an input
selector value. For a no-wire loopback, drive a verified unused exposed pad and
enable its input, then route that **pad number** to the receiving peripheral.
Save/restore both routes and pad configuration. The signal IDs above identify
peripheral ends (Matrix); pad routing uses the existing S31 GPIO binding,
whose basis is IDF `esp_hal_gpio/esp32s31/include/hal/gpio_ll.h:175–180,330–336,650–670`.
Test pin selection excludes USB, BOOT,
flash/PSRAM and other board-connected nets by the Waveshare schematic page 1.

| `selftest_s31` check | What no wiring can prove | Explicitly cannot prove without wiring/equipment |
| --- | --- | --- |
| `peripheral_gates` | Per-module readback, reset then reconfigure, sibling gate preservation, primary-guard failure on core 1 via an isolated terminal scenario | Clock accuracy, power consumption, every analog reset effect |
| `gdma_ahb/axi/lp_m2m` | SRAM patterns/guards, multiple descriptors, IN/OUT IRQ routing, cancellation/restart and no stale completion per bus | PSRAM/cache coherency, peak bus bandwidth, external peripheral handshakes |
| `timg_all` | Four independent counters versus SYSTIMER, reload/one-shot alarms, IRQ acknowledgement, snapshot timeout, sibling/watchdog policy | Absolute crystal accuracy and worst ISR latency under untested workloads |
| `rmt_led_loopback` | Route TX0 to GPIO60, RX0 from same pad; validate finite item durations/levels and done/error delivery. Red/green/blue/off sequence is observable by a human. | Automated proof of LED color/light, Q1 rise times or 5 V signal integrity; optical sensor/scope required |
| `i2c_no_peer` | SCL/SDA routing/readback, idle pull state, missing-slave NACK and stuck-line timeout/recovery using a test-owned driven pad; no accidental success | Successful addressed transaction, repeated START against a real slave, clock stretching with a real target. The check uses no I2C slave. |
| `spi_fifo_loopback`, `spi_dma_loopback` | MOSI output and MISO input on same unused pad, TX/RX pattern, all modes at conservative rates, lengths across FIFO/descriptor boundaries, both instances | External device CS/setup/hold behavior, high-speed pad timing, electrical multi-line operation |
| `ledc_edges` | Route each group's PWM to a test pad, RMT RX observes edge count/high-low duration; duty endpoints, stop and group isolation | LED load response, analog output quality, unimplemented fades |
| `adc_all` | One frame per scan on either SAR, tag order and total scan time, SRAM guards, `Overflow` after a stop deliberately delayed past EOF, a clean next frame with a different pattern, and comparison with one-shot on a driven pad | Absolute analog accuracy or a known voltage on floating pads |
| `twai_loopback` | Same-pad loopback with no transceiver on both instances. Verify framing, filters, FIFO overrun, RX flush and cleanup through the public API. | [Step 12 terminated-bus checks](#twai-checks) |
| `i2s_loopback` | On both instances: duplex data on one pad, TX-only and RX-only, both sample widths, shortest and longest transfers, exact BCK edge counts, duration with integer and fractional dividers, refusals, a timeout beside sibling DMA traffic, a restart after it, and restored pads | External codec timing, pad loading, absolute clock accuracy, stop behavior at other clock rates, a timeout between the two DMA arms and the fault exits |
| `pcnt_edges` | GPIO pulses into each group, signed edge/control modes, filters, limits and watchpoints polled through `take_event`, also after a stop | External encoder noise tolerance or sustained maximum edge rate |
| `mcpwm_capture_fault` | PWM pad into same group's capture input, measured period/duty and safe stopped level; route a controlled pad to fault input and require explicit restart (Matrix:184–282; TRM §31.3) | Power-stage dead time, motor safety, fault-pin electrical latency under real loads |

Host transition tests inject every event class in every applicable phase, with
special focus on completion+cancel and error+EOF while interrupts are masked.
The primary guard harness tests core-1 rejection before the first handle read.
Cross-target builds retain C3/C6/H2 and P4 behavior; implementation PRs run the
full reached Ports workflow, lint, and the S31 acceptance gate. Build results
are not substituted for board evidence.

## Open questions

- Confirm WS2812B-1010 timing tolerances against its exact fitted revision before claiming protocol margins; the IDF encoder supplies a starting waveform, not a board-specific LED datasheet.
- Measure RMT refill latency with core-0 RTOS/USJ traffic before admitting refill mode.
- PSRAM/TCM DMA access, cache maintenance, FD CAN frames, LP-core ownership, ETM automation and sleep retention require separate designs before implementation.

### Submission and recovery completion guards

Blocking I2C and CPU-buffer SPI validate their deadline budgets before
submission. After initial descriptor preparation they recheck expiry before
admission, and recheck at each hardware trigger, including after SPI UPDATE.
The owning foreground entry samples SYSTIMER before the bounded masked
launch step or SPI's USR trigger, with bounded masked work and interrupt
delay after the sample covered by the late-completion timeout rule.

A zero I2C timeout returns `UnknownAbort` without borrowing vectors or
starting a transaction. Explicit I2C recovery validates its budget before
resetting the controller or starting SCL pulses.

An I2C blocking submission reserves its generation under the service mask
before starting hardware. The reservation extends through deadline stop
and recovery, and only the blocking caller can consume that generation
until it releases the reservation. ISR status and cancellation can still
reconcile the hardware. SPI poll already requires foreground context, and
calls from different tasks follow invariant 3.

An I2C reconciliation requesting FSM reset cannot publish a completion
from that snapshot's idle bit. The machine stays stopping until a later
snapshot proves idle, including the end of the hardware SCL pulse train.
While a device still holds SCL low, no snapshot proves idle: a blocking
alias's deadline stop then faults the bus and the alias returns `Timeout`.

A blocking I2C or SPI alias that returns without consuming its own
generation (its stop and recovery both failed) remembers it. Once an
explicit `recover` publishes that generation's terminal, the next blocking
submission consumes it instead of being refused as `Busy`. A terminal of
any other generation stays for its own caller.

### Recovery reservations and failure admission

I2C recovery reserves the owned bus under the core-0 mask before reset.
The reservation remains set through the SCL pulse wait and final idle
proof, and is cleared under the mask on every exit. All competing
hardware entries, including ISR diagnostics, status, poll, cancel and
deinit, return Busy while reserved. Handle creation does not touch
hardware. Other owner claims remain excluded by the published owner slot.
The pulse deadline remains twice nine SCL periods plus 100 us with the
existing finite poll backstop; interrupts are restored throughout the
wait. Register setup and final reconciliation alone run under the mask.

Every lease-reset recovery checks non-mutating reset admission under the
same core-0 critical section as fault publication and reset. An unavailable
lease or shared gate returns before fault publication, preserving the prior
driver state. After admission, fault is published before the first hardware
change; the reset repeats its admission check while that mask remains held.
TIMG reuses an already validated divider, so divider conversion after reset
cannot fail for the accepted configuration.

I2C and SPI recovery enter fault before controller reset, retaining any
pending generation and result. Every later failure, including pulse
timeout, failed idle proof or SPI configuration handshake failure, leaves
admission faulted. Only successful recovery publishes ready. SPI retains
its existing entry reservation across its unmasked configuration
handshake.

TIMG recovery faults the selected timer before group reset; its existing
ownership remains held on failure.
RMT group recovery retains a fault flag on reset failure; group status
reports fault and channel claims return Failed until successful recovery
or group teardown. Reset admission still requires no claimed channels.
These reset paths contain fixed register operations and idle snapshots,
with no hardware wait under the mask.

Recovery reserves I2C before sampling its deadline clock. The SYSTIMER
snapshot helper itself polls hardware, so that sample and budget creation
run outside the mask, before reset or any recovery hardware change.
A budget failure clears the reservation without faulting a ready bus.
The same no-wait rule includes polling helpers called by a masked scope,
not just loops written directly in it.

### TIMG and RMT lifecycle context amendment

TIMG `claim`, `configure`, `set_alarm`, `start`, `read`, `status`, `poll`,
`cancel`, `stop`, `recover` and `deinit` are foreground-only. RMT channel
`claim`, `configure`, TX/RX `start`, `status`, `poll`, `cancel`, `stop`,
`recover` and `deinit` are foreground-only. Each returns `Busy` from a
core-0 ISR immediately after the primary guard, before inspecting storage.
This restriction precedes the phase admission tables above.

This serializes TIMG UPDATE latches and final-count publication with all
lifecycle entries, including terminal consumption and restart. It also
keeps TIMG reads and both drivers' stop deadlines attached to the generation
that admitted them. Interrupt handlers may still record bounded events
under the mask; they cannot consume a terminal or start a new generation.
No hardware wait is moved under the mask.

TIMG `rate_hz`, `ticks_from_us`, `interrupts_seen` and pure `source` are ISR-callable.
The first three validate ownership under the mask. RMT channel `diagnostics`; group `rate_hz`, `status`, `interrupts_seen`, `recover`, `deinit` remain
ISR-callable under their existing masks and phase admission (group reset
and teardown require no claimed channel). Group `init` remains foreground
only. Internal handlers remain ISR-only dispatch. SPI retains its
`entry_active` reservation across servicing gaps; I2C status/poll/cancel
retain a single mask through reconciliation and publication.

I2C stop deadline publication revalidates the owner and admitted generation
under the mask after sampling the clock. It reconciles late completion
before faulting: an ISR may have completed, consumed and released the bus
in that gap. A released owner returns `Unavailable`; a completed owned
stop returns successfully instead of faulting a ready bus.

Deadline reconciliation for blocking aliases and helpers samples the clock
after servicing hardware, before accepting completion or ready. Expiry wins
even when stop subsequently proves idle; I2C's completed STOP cannot turn an
expired transaction into success. The prohibition on starting hardware after
expiry applies only to the blocking call or stop in its own context, so
deadline-free ISR service of an asynchronous I2C transfer may advance payload
until foreground cancellation takes effect or issue the STOP list after the
foreground deadline, with the foreground still faulting the bus and requiring
recovery if it cannot prove idle. TIMG snapshot completion follows the same
rule. SPI cancellation discards a loaded CPU chunk whose UPDATE has not yet
triggered USR, without counting its bytes; only the shifting chunk counts.

### RMT RAM transfers

Start validates the arguments before entering the mask. Under the first
mask it checks ownership and reserves the generation, with failed admission
leaving state and registers untouched. The FSM is idle and the channel's
events are disabled. TX resets its RAM pointers and RX takes APB ownership
before leaving the mask. After the foreground fills TX RAM or zeroes RX
RAM, a second mask covers returning RX ownership, clearing stale events,
arming delivery and starting the FSM.

RX service proves idle, reconciles events and takes APB ownership under the
first mask. It stays in draining or stopping during the copy. Under the
second mask it returns RAM ownership, reconciles any remaining events and
publishes the terminal result. GDMA likewise fills and scans descriptors
in foreground outside the mask. TIMG operates on scalar register values.

| Core-0 ISR entry | During TX fill, RX clear or RX copy |
| --- | --- |
| RMT interrupt handler | Dispatches using enabled pending bits. The transferring channel's events are disabled from ready through start preparation or from quiesce through publication. Other channels' events are recorded normally. |
| Channel status | Returns `Busy` before attempting service. |
| Channel poll | Returns `Busy` before attempting service or consuming a result. |
| Channel cancel | Returns `Busy` before recording events or requesting stop. |
| Channel stop | Returns `Busy` before reading the clock or requesting stop. |
| Channel diagnostics | Takes a masked snapshot of register and diagnostic fields only. It may observe the intermediate hardware state and cannot see a new completion before publication. |
| Group rate, status and interrupt count | Read group metadata only. |
| Group recover and deinit | Return `Busy` because the channel remains claimed. |

The caller serializes foreground calls across the group throughout each
transfer. Channel claim, configure, start, recover and deinit, and group
init, also reject ISR entry.

### Cancellation reconciliation and vector service bounds

SPI and I2C cancellation inhibit continuation before the first hardware
reconciliation. Latched final completion and errors retain their precedence;
a partial completion drains and counts only the segment already started.
I2C may issue the STOP required to release the bus, but no new payload.
SPI stop uses the same cancellation entry.

SPI and I2C accept empty entries anywhere as no-ops. A zero-total list
keeps the existing empty-transfer semantics. Both blocking and asynchronous
entry points use overflow-checked totals in foreground, before the
blocking empty-transfer and duplex checks.

Independent TX and RX cursors cache nonempty spans for the next hardware
copy. Initial TX preparation runs in foreground before submission. Each
masked service step visits at most one FIFO's worth of vector descriptors
per direction, then copies at most one FIFO's worth of bytes per direction.
If a run of empty entries exceeds the step budget, the cursor resumes on
the next service step. I2C prepares RX spans before starting each list,
including the first read-only list in foreground, so END can always
scatter its received bytes before publishing progress. SPI leaves the
hardware event latched until preparation finishes. A very long run of empty entries may cause a timeout: I2C holds
SCL low at END (TRM §26.6.4.1), and SPI descriptor preparation consumes
time from the blocking transfer budget. Callers retain vectors and buffers
under the existing borrowing contract.

TIMG cancel suppresses periodic alarm rearming during both snapshots;
latched alarms still count. RMT reconciliation never schedules another payload.
