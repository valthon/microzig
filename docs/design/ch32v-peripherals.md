# WCH CH32V ADC, timers, flash, watchdogs, RTC and CAN

Covers: port/wch/ch32v/src/hals/, port/wch/ch32v/src/cpus/main.zig, port/wch/ch32v/src/boards/, examples/wch/ch32v/

## Purpose

HAL drivers for the CH32V peripherals that issue #189 lists as missing: ADC, timers (PWM, input
capture, output compare, encoder, timer synchronisation), on-chip flash programming, the
independent and window watchdogs, RTC with backup registers, reset cause, and CAN. One API serves
CH32V20x and CH32V30x where the hardware is shared; the difference tables below say where it is
not. Each driver uses the chip's own acceleration: ADC scans by DMA, timer DMA requests and
burst transfers, 256-byte fast flash pages, CAN hardware filters and receive FIFOs.

This design does not cover the DAC, TKEY, OPA, the user option bytes (read protection, write
protection, IWDG hardware mode), dual ADC mode, or time-triggered CAN.

None of these peripherals has a CH32V103 driver: the V103 has no deadline clock, and every driver
here bounds its waits with one (Invariants). `hals/ch32v103.zig` does not start `time` ("SysTick
driver differs on 103, so time is not enabled here") and declares no `default_interrupts`, and
`chips/ch32v103.svd` models only `STK_CTLR` for SysTick, no counter register. The V103 column of
the Family differences table is kept for reference; the V103 time base comes first (Open
questions).

Sources: CH32F/V20x_V30x_V31x Reference Manual V2.5 (cited "RM §n"); CH32V203 datasheet V2.7
(cited "DS V2.7 <table or section>"), which covers the V20x_D6 and V20x_D8 (V203RB) parts only; the
RM does not cover CH32V103, so V103 facts come from `port/wch/ch32v/src/chips/ch32v103.svd` and say
so. Where the datasheet and the RM disagree, the datasheet (part-specific and newer) is followed and
the conflict is named at the spot. WCH's EVT library (openwch/ch32v20x,
`EVT/EXAM/SRC/Peripheral/src/ch32v20x_*.c`, cited "SDK") is read for undocumented behaviour; its
defects become the rules under Invariants.

## Code map

All in `port/wch/ch32v/src/hals/`, exported from `ch32v20x.zig` and `ch32v30x.zig`
where the family has the peripheral:

- `adc.zig:Adc(comptime unit)`: calibration, single reads, DMA scans, continuous DMA, internal
  channels, temperature conversion.
- `timer.zig:Timer(comptime instance)`: time base, `pwm`, `capture`, `compare`, `encoder`,
  `master`/`slave` synchronisation, DMA requests and burst DMA.
- `flash.zig`: `Region`, `erase_page`, `erase_block`, `program_page`, `read`, `erased_halfword`.
- `watchdog.zig`: `iwdg` and `wwdg` namespaces, `reset_cause`, `debug_freeze`.
- `rtc.zig`: `Rtc` (counter, alarm, prescaler) over `backup_domain` access; `backup.zig`: data
  registers and tamper; `power.zig`: `enable_backup_access` (PWR DBP).
- `can.zig:Instance(comptime controller)`: `Frame`, `Identifier`, `Timing`, `Filter`, `Config`,
  interrupt-driven receive ring and transmit slots, and the CAN-only vectors (CAN1_RX1 37,
  CAN1_SCE 38, CAN2_TX 79, CAN2_RX0 80, CAN2_RX1 81, CAN2_SCE 82). Shaped like
  `port/espressif/esp/src/hal/twai.zig`.
- `irq_share.zig`: the handlers for vectors 35 and 36, shared by USBD and CAN1 on V20x and V30x,
  with a service slot for each and the PFIC enable of both lines; internal, not exported.
- `time.zig`: the selected HAL time base and its deadline constructors.
- `claim.zig`: `hal.Claim` holds one peripheral instance's claimed flag.
- `dma_bounds.zig`: `check(address, count, element_size)` validates the DMA1 memory-side range
  (DMA1 boundary rule under Invariants).
- `flag_clear.zig`: `rw0(flags, clear)` and `rw1(flags, clear)` compute the flag bits of a
  whole-register write.
- `clocks.zig:peripheral`: maps `CAN1`, `CAN2`, `BKP`, `PWR`, `WWDG`, `TIM5`..`TIM10` to
  their clock gates (RM §3.4.7–8). Driver constructors validate instance availability because
  the family SVDs include gates that may be absent on a particular chip.
- `rcc_gate.zig`: the one path for read-modify-writes of the RCC gate and peripheral reset
  registers (`AHBPCENR`, `APB2PCENR`, `APB1PCENR`, `AHBRSTR`, `APB2PRSTR`, `APB1PRSTR`), each
  in a critical section. `pulse_reset` asserts and releases a reset in one section, and
  `with_bits` sets gate bits around a probe and clears only the bits it set.
- `can_gates.zig`: the CAN gates, which `deinit` releases once no attached controller needs them.
- `boards/QTPY_CH32V203.zig`: Adafruit QT Py CH32V203 (CH32V203G6U6), a copy of `LANA_TNY.zig`
  (same chip, USBD, HSI) with the QT Py pin names.
- `examples/wch/ch32v/src/selftest_*.zig`: the bench self-tests under Evidence.

## Invariants

These apply to every driver here.

- **Bounded waits.** Every hardware poll has a deadline and every call that polls has
  `error.Timeout` in its error set. A wait on an outside event (a capture edge, a scan, CAN bus
  traffic, an oscillator start) takes the deadline from the caller; a wait whose length the
  hardware fixes derives its deadline inside the call from the figure in the timing table, with the
  margin rule below. The SDK's polls are unbounded (`FLASH_ErasePage_Fast`,
  `FLASH_ProgramPage_Fast`: `while(FLASH->STATR & SR_BSY)`; `Get_CalibrationValue`:
  `while(ADC_GetCalibrationStatus)`; `RTC_WaitForLastTask`) or bounded by a loop count with no time
  basis (`INAK_TIMEOUT 0xFFFF` in `ch32v20x_can.c`).
- **Deadline type.** Form every `mdf.time.Deadline` from `hal.time.get_time_since_boot`.
  Duration-taking operations form an absolute deadline on entry. Flash, RTC and IWDG
  use the same deadline through completion and recovery within a call. Pass the HAL
  time reader to `time.wait_until_ready`. Report completion sampled after expiry as
  `Timeout` except where the capture DMA poll rule below gives a terminal sample
  precedence. See [CH32V startup](ch32v-startup.md) for absolute-deadline callers,
  migration and admission when the selected time cannot serve the wait.
- **Deadline margin.** Apply the driver's margin to typical datasheet times.
  When computing from the specified minimum oscillator rate, use that rate directly.
  DS V2.7 Tables 4-17 and 4-27.
- **A deadline from a clock the caller configures is computed from the configured clock.** ADCCLK
  (from PCLK2 and `ADCPRE`), RTCCLK (from `RTCSEL`, the HSE frequency and divider) and the CAN bit
  rate (from `Timing`) are read from the configuration the call runs under, never from a fixed
  figure for one setting. Budget waits from nominal clocks with margin. Use the minimum LSI rate.
- **Select clocks and admit drivers through the shared startup contract.**
  [CH32V startup](ch32v-startup.md) defines the profiles, live rate queries, clock handoff and
  admission order. Admit a wait only when the selected time remains usable through any
  interrupt mask or flash fetch stall. Flash, timed RTC entries and IWDG
  start require an explicit clock preset. Keep the admitted clock and rate stable through
  completion and cleanup. Serialize peripheral gate and reset read-modify-write pairs, including the
  timer, watchdog and backup-domain paths, through `rcc_gate.zig`.
- **Check every error flag, then read back.** After each flash operation the driver checks `EOP`
  and `WRPRTERR` and compares the target with the intended bytes (RM §32.5.3 step 5). The
  CH32V20x/V30x `FLASH_STATR` has no programming-error flag (RM §32.4.3 lists BSY, WRBSY,
  WRPRTERR, EOP, EHMODS), so the read-back is the only check against a failed program. RTC writes
  end on `RTOFF` (RM §6.2.3 step 5); watchdog configuration reads back `PSCR`/`RLDR` once `PVU`/`RVU`
  clear (RM §7.3.4).
- **Flag clears are a whole-register write with a named mask per register**, never a
  read-modify-write: the cleared flag gets the clearing value, every other write-to-clear flag in
  the register gets the value that leaves it alone, every RW control bit gets its current value,
  and every write-1 action bit gets 0. The shared `flag_clear` functions take a register's named
  mask of writable flags and the subset to clear. The driver supplies any required RW control
  bits separately. Apply these rules to the following registers:

  | Register | Flags (access) | Other bits a careless write changes | Clear mask rule |
  | --- | --- | --- | --- |
  | `RTC_CTLRL` (RM §6.3.2) | `RSF`, `OWF`, `ALRF`, `SECF` (RW0) | `CNF` (RW): writing 1 enters configuration mode | `CNF`=0, target flag 0, other flags 1 |
  | `ADCx_STATR` (RM §12.3.1) | `STRT`, `JSTRT`, `JEOC`, `EOC`, `AWD` (RW0) | none | target 0, others 1 |
  | `TIMx_INTFR` (RM §15.4.5) | `CCxOF`, `TIF`, `CCxIF`, `UIF` (RW0) | none | target 0, others 1 |
  | `WWDG_STATR` (RM §8.3.3) | `EWIF` (RW0) | none | write 0 |
  | `FLASH_STATR` (RM §32.4.3) | `EOP`, `WRPRTERR` (RW1) | none | target 1, other 0 |
  | `CANx_TSTATR` (RM §24.7.3) | `RQCPx`, `TXOKx`, `ALSTx`, `TERRx` (RW1Z) | `ABRQx` (RW1): writing 1 aborts mailbox x | the four flags of one mailbox 1, every `ABRQ` 0 |
  | `CANx_RFIFOx` (RM §24.7.4, §24.7.5) | `FULLx`, `FOVRx` (RW1Z) | `RFOMx` (RW1Z): writing 1 releases a frame | target 1, `RFOMx` 0 |
  | `CANx_STATR` (RM §24.7.2) | `SLAKI`, `WKUI`, `ERRI` (RW1Z) | none (other bits RO) | target 1, others 0 |
  | `BKP_TPCSR` (RM §4.3.4) | `TEF`, `TIF` cleared through `CTE`, `CTI` (write 1) | `TPIE` (RW) | `CTE`/`CTI` 1, `TPIE` current |

- **A flag is cleared before the action that sets it again**, never only after
  (`DRIVER_DESIGN.md` §3). Each peripheral's event table lists, per flag, the action it is cleared
  before.
- **One owner per peripheral instance.** Handles are not copied. Each owned instance (each ADC
  unit, each timer, the flash controller, the IWDG, the WWDG, the RTC, each CAN controller) has a
  `claimed` flag, set at entry to its `init` (or `start`) under a critical section; a second claim
  without the matching `deinit` returns `error.Busy`, so every such `init` has `Busy` in its error
  set. Use one `hal.Claim` per instance. Call `release` after teardown, or after cleaning up a
  failed initialization that leaves the instance available. The IWDG and WWDG have no `deinit`
  (neither can be stopped, RM §7.2.1, §8.3.1), so their claim lasts until reset.
- **No DMA write after return.** Every DMA user here leaves with the DMA channel's `EN` cleared
  first and then the peripheral's request bit (ADC `DMA`, timer `CCxDE` or `UDE`) cleared, before it
  returns: `scan`, `capture_dma` and `burst_dma` on every path, `Timeout` and errors included;
  `start_continuous` on its error paths, and the ring it arms on success stays the hardware's until
  `Continuous.stop` or `latest`'s abort returns. So no request that arrives later moves data into or
  out of a caller's buffer (same class as the `spi.zig` DMA defects in
  [`base-interfaces.md`](base-interfaces.md), #78). On a transfer error the hardware has already
  cleared `EN` (RM §11.2.1); the request bit is still cleared by the driver.
- **Share DMA1 reservations.** ADC and timer transfers reserve their channels until the request is
  off and the channel flags are cleared. Public direct DMA setup has fallible `try_setup_transfer`
  and `try_setup_fixed_transfer` entry points for conflicts with those reservations. The original
  setup entry points panic on a conflict. A direct caller owns its channel until `stop`, must
  coordinate with other direct callers, and must disable its peripheral's requests before sharing
  the channel. The SPI and I2C HALs scope their requests to their DMA transfers.
- **Check start deadlines at the hardware action.** ADC single and scan, timer capture and both
  burst directions, and SPI DMA check immediately before the trigger, request enable, or
  release of the capture gate. I2C DMA checks immediately before enabling the request and again
  immediately before releasing ADDR by reading STAR2. I2C reserves the DMA channel before
  issuing START, so a local reservation failure cannot reach the target. Mask interrupts across the final check and the hardware action.
  An expiry after DMA setup disables DMA and releases the reservation before returning. For
  completion, check the deadline on both sides of reading readiness. Clock sampling and
  MMIO accesses remain separate hardware operations.
- **The startup profile owns the boot counter.** TIM2 mode reserves the timer and its update
  vector. Select the SysTick profile to free TIM2 while retaining HAL time. See
  [CH32V startup](ch32v-startup.md).
- **Lot-dependent behaviour assumes the worse lot.** The RM ties several features and errata to a
  digit of the lot number, and no register the RM documents holds the lot number, so firmware
  cannot read it at run time. A
  feature present only on some lots is not offered (ADC2's own DMA request, `ADCx_AUX`); a
  restriction on some lots applies to every chip of the family (the DMA1 boundary rule); a value
  that differs by lot (the RTC HSE divider on V20x_D6) must be passed by the caller. The only run-time
  variant checks are the two undocumented ones the SDK makes (CAN filter copy, below), which the
  driver mirrors and names in a comment. Variant facts that do not depend on the lot are chosen at
  comptime from the chip.
- **DMA1 boundary rule.** On the lots RM §11.2.3 note 1 names, a DMA1 transfer must not cross a
  64 KB boundary (128 KB for channels 2-5 on some of those lots). Every DMA1 user here (`scan`,
  `start_continuous`, `capture_dma`, `burst_dma`) checks at run time that its memory-side range
  `[address, address + count × size)` does not cross a 64 KB boundary on any DMA1 channel and
  returns `error.DmaBoundary` before arming. The check runs on every chip: on V20x, whose SRAM is at
  most 64 KB, it never fires for SRAM, but a flash source for `burst_dma` can cross. The existing
  `dma.zig` users (SPI, I2C, USART) do not check; that gap is listed under Open questions.
- **No undocumented register is written** except where the SDK does so for a workaround; each such
  write cites the SDK function and is listed under Open questions.

## Family differences

V20x_D6 is CH32V203x6/x8, V20x_D8 is CH32V203RB, V20x_D8W is CH32V208. "DS V2.7" rows apply to the
two V203 columns; the V208, V30x and V103 datasheets are not read (Open questions).

| Feature | V20x_D6 (V203x6/x8) | V20x_D8 (V203RB) | V20x_D8W (V208) | V30x | V103 (SVD) |
| --- | --- | --- | --- | --- | --- |
| ADC units | 2 (DS V2.7 Table 2-1) | 1 (DS V2.7 Table 2-1 "16@1"; the RM product overview says 2) | 1 (RM overview) | 2 (RM overview) | 1 |
| ADC PGA, `BUFEN` (RM §12.3.2) | yes | yes | yes | yes | no (the SVD has neither field) |
| ADC2 own DMA request (RM §11.2.3 Table 11-3 note 1) | no | no | no | not used: lot-dependent | n/a |
| `ADCx_AUX` short sample times (RM §12.3.15 note) | no | no | no | not used: lot-dependent | no |
| Advanced timers (RM §14.1) | TIM1 | TIM1 | TIM1 | TIM1, 8, 9, 10 | TIM1 |
| General timers | TIM2-4 (DS V2.7 Table 2-1) | TIM2-4, TIM5 32-bit (DS V2.7 Table 2-1; the RM overview lists TIM2-4) | TIM2-4, TIM5 32-bit (RM §15) | TIM2-5 (RM §15) | TIM2-4 |
| Basic timers TIM6/7 (RM §16) | no | no | no | yes | no |
| DMA1 boundary rule (RM §11.2.3 note 1) | applied (never fires for SRAM) | applied (never fires for SRAM) | applied | applied: the erratum's chips | n/a |
| Flash fast page | 256 B (RM §32.5.6) | 256 B | 256 B | 256 B | 128 B erase (`FTER` description), `BUFLOAD`/`BUFRST` |
| Fast block erase | 32 KB `BER32` (RM §32.4.4) | 32 KB | 32 KB | 32 KB | none |
| Zero-wait area R0WAIT | 32 KB (x6), 64 KB (x8) (DS V2.7 Table 2-1 note 1) | 128 KB; 144 or 160 KB by user word (DS V2.7 Table 2-1 note 2) | datasheet not read | datasheet not read | n/a |
| Program/erase address limit | `FLASH_BASE` + 224 KB (DS V2.7 Table 2-1 note 1; the SDK `ValidAddrEnd` `+0x38000` agrees) | `FLASH_BASE` + 224 KB (DS V2.7 Table 2-1 note 1; the SDK's `+0x78000` exceeds the part) | nominal size from the chip definition (SDK `+0x78000` unchecked) | nominal size from the chip definition | n/a |
| `FLASH_ACTLR` latency register | no | no | no | no | yes (`LATENCY`, `PRFTBE`) |
| Backup data registers (RM §4.3 note) | 10 | 42 | 42 | 42 | 10 |
| LSI frequency, min/typ/max | 25/39/60 kHz (DS V2.7 Table 4-14) | 25/32/45 kHz (DS V2.7 Table 4-14) | 40 kHz nominal (RM §3.4.10); D6 bounds used | same as V208 | same as V208 |
| RTC HSE divider, `RTCSEL=11` | /512 or /128 by lot (RM §3.4.9); DS V2.7 §2.5.12 says /128: caller passes it | /512 (RM §3.4.9); DS V2.7 §2.5.12 says /128: caller passes it | /512 (RM §3.4.9) | /128 (RM §3.4.9) | per SVD |
| CAN (RM §9.3 Tables 9-2..9-5) | CAN1; none on V203F8 (DS V2.7 Table 2-1) | CAN1 | CAN1 | CAN1; CAN2 on D8C (V305/V307/V317), IRQ 79-82 | none |
| USBD + CAN share 512 B SRAM (RM §21.2.2) | yes | yes | yes | yes | n/a |
| Lock-up reset flag `EXTEN_CTR.LKUPRST` (RM §33.2.1) | yes | yes | yes | yes | per SVD |
| Debug freeze `DBGMCU_CR` (RM §34.2.1) | CSR 0x7C0 | CSR 0x7C0 | CSR 0x7C0 | CSR 0x7C0 | SVD: memory-mapped `DBG` at 0xE000D000 |

The V20x SVD declares TIM8/9/10, TIM5 and 42 backup registers for every V20x part; the HAL limits
instances per variant from the table above, not from the SVD.

## ADC

### API sketch

```zig
pub const Channel = enum(u5) { in0, ..., in15, temperature = 16, vrefint = 17 };
pub const SampleTime = enum(u3) { c1_5, c7_5, c13_5, c28_5, c41_5, c55_5, c71_5, c239_5 };
pub const Config = struct {
    sample_time: SampleTime = .c239_5,
    buffer: bool = false,          // BUFEN, set after calibration; forced on by TSVREFE
    gain: enum { x1, x4, x16, x64 } = .x1, // PGA, set after calibration; needs buffer
    sdk_offset: bool = true,       // see "Calibration offset"
};
pub const Error = error{ Timeout, ClockTooFast, ClockConflict, InvalidSequence, InvalidConfig, Busy,
                         DmaTransferFailed, DmaBoundary, Overrun, NoData, Stopped };

pub fn Adc(comptime unit: enum { adc1, adc2 }) type { // adc2: compile error where the chip has one ADC
    fn init(config: Config) Error!@This();          // claim, power, tSTAB, calibrate (internal deadlines)
    fn read(self, ch: Channel, timeout) Error!u12;  // one regular conversion, polled EOC
    fn scan(self, comptime dma: hal.dma.Channel, chans: []const Channel,
            out: []u16, timeout) Error!void;         // adc1 only: SCAN + DMA, one pass
    fn start_continuous(self, comptime dma: hal.dma.Channel, chans: []const Channel,
            ring: []u16) Error!Continuous;           // adc1 only: SCAN+CONT + circular DMA
    fn enable_internal(self) void;                   // TSVREFE (ADC1 only), waits for settling
    fn deinit(self) void;
};
pub const Continuous = struct {
    fn latest(self, out: []u16) Error!void;          // copies the last complete pass
    fn stop(self) Error!Adc(.adc1);                  // back to idle, hands the ADC back
};
pub fn temperature_c(mv: i32) i32;                   // factory reference word 0x1FFFF720, SDK formula
```

### Rules

- Writing `ADCx_CTLR2` with `ADON` already 1 and no other bit changed starts a conversion
  (RM §12.3.3, `ADON`). Every `CTLR2` write must change at least one bit or run with `ADON=0`.
  Skip a write that would leave `CTLR2` unchanged while the ADC is powered.
- ADCCLK ≤ 14 MHz (RM §12.2.2 item 2, DS V2.7 Table 4-27). The first claimed ADC selects
  the shared RCC.ADCPRE from PCLK2, or returns `ClockTooFast` if no divider meets the limit.
  A second ADC that would select another divider returns `ClockConflict` without changing
  ADCPRE. The first divider stays in effect while either ADC is claimed, including calibration,
  DMA streaming and abort recovery. At every conversion start, the driver reads ADCCLK from
  PCLK2 and ADCPRE and programs sampling from that value. A conversion with an over-limit
  ADCCLK fails with `ClockTooFast`. Keep clocks stable during a call or continuous stream.
  `Continuous.stop` computes its drain wait from the programmed cycle count and current ADCCLK.
- Power on and wait tSTAB before calibration. Respect the ADON lead-in, wait for
  RSTCAL to clear, then wait for CAL to clear. Size the polls from the datasheet
  and calibration clock with margin (RM §12.2.2, DS V2.7 Table 4-27).
- Calibrate with the buffer off, before setting `BUFEN` or `TSVREFE`: with `TSVREFE` or `TKENABLE`
  set the buffer is forced on, and the RM asks for calibration with the buffer off (RM §12.3.2
  `BUFEN` note 1). So `init` writes `BUFEN` and `PGA` from `Config` only after calibration. The
  gain needs the buffer (RM §12.3.2 `PGA` note): `gain` other than `x1` with `buffer = false` is
  `InvalidConfig`.
- With the buffer on, respect the documented minimum sample time (RM §12.3.2 `BUFEN`
  note 2); `init` returns `InvalidConfig` for `buffer = true` with `c1_5`.
- Compute the ADC single-conversion budget before triggering and poll against the selected time base.
  The wait uses the earlier of the caller's deadline and the hardware budget. Calibration
  uses that same time base. Mask interrupts across the final start-deadline check
  and trigger. Mask across the full poll only if the selected counter can still account for
  elapsed time. Check this bound at admission.
  A completion observed after the deadline returns `Timeout`.
- After calibration `RDATAR` holds the calibration code (RM §12.2.2 item 4), and a conversion can
  end after `stop` with no DMA consumer. `EOC` is cleared by writing 0 or by reading `RDATAR`
  (RM §12.3.1). So `read` clears `EOC` (`ADCx_STATR` mask, Invariants) and reads `RDATAR` once,
  discarding it, before it starts the conversion.
- Only ADC1 drives a DMA request (RM §12.2.7 note 2). ADC2's own DMA request exists only on some
  V30x lots (RM §11.2.3 Table 11-3 note 1) and is not used (worse-lot rule). ADC2's results reach
  DMA only in dual mode, which is out of scope here. So ADC2 is single-conversion and polled only:
  `scan` and `start_continuous` on ADC2 are compile errors. The injected group has no DMA
  (RM §12.2.2 item 5); the API does not expose it in this round.
- ADC1 DMA is DMA1 channel 1 (RM §11.2.3 Table 11-2). `scan` and `start_continuous` apply the DMA1
  boundary rule (Invariants) to `out` and `ring`.
- `start_continuous` requires `ring.len == 2 × chans.len` and `chans.len` 1..16, else
  `InvalidSequence`: each half of the ring holds one pass.
- `latest` finds the last complete pass from the channel's `CNTR` (next index = `ring.len − CNTR`)
  and detects a DMA write into the copy from the half-complete flags, which count completions
  where two `CNTR` samples cannot count laps:
  1. First-pass latch: until `Continuous.has_pass` is set, `latest` reads `HTIF`/`TCIF`; neither
     set → `NoData`; either set → `has_pass = true`. The flags are not the latch after this point.
  2. Clear `HTIF` and `TCIF` with one `DMA_INTFCR` write of `CHTIFx` and `CTCIFx` only (never
     `CGIFx`, which also clears `TEIF`, RM §11.3.2).
  3. Read `CNTR`: the position is in half H; the copied half C is the other one.
  4. Copy C into a staging buffer. Publish the corrected samples to `out` only after step 5 succeeds.
  5. Read the flag that marks H complete (`HTIF` for the first half, `TCIF` for the second). DMA
     can write into C only after it completes H, so the flag set means C may be torn, whether the
     DMA got one word into C or one or more laps round: the copy is discarded and `latest` returns
     `Overrun`. Clear means no write reached C between steps 2 and 5.
  A completion of H between step 4's end and step 5's read gives a spurious `Overrun`; the caller
  retries. At rates where one half pass is shorter than the copy, every call returns `Overrun`,
  which is the truth.
- `Continuous.stop` clears `CONT`, waits one pass time (the sequence in flight ends, so the ring
  holds whole passes), clears the DMA channel's `EN` and then the ADC's `DMA` bit, then clears
  `EOC` and reads `RDATAR` so a conversion that ended with no DMA consumer leaves no stale result.
  The ADC stays powered and calibrated. If `stop` detects TEIF, it aborts and returns
  `DmaTransferFailed`. A second `stop` hands back the recovered ADC.
- Abort (Invariants, no DMA write after return): `scan` on `Timeout` or `DmaTransferFailed`, and
  `latest` on `DmaTransferFailed`, run the same sequence before returning: clear the DMA channel's
  `EN` (already clear after a transfer error, RM §11.2.1); clear the ADC's `DMA`, `CONT` and
  `EXTTRIG` bits, so no request and no new sequence follows; clear `ADON`, which ends the
  conversion in flight and powers the ADC down (RM §12.2.2 item 1); wait tSTAB and set `ADON`
  again, as `single`'s `Timeout`; clear `EOC` and read `RDATAR`; clear the channel's DMA flags with
  `CGIFx`. The ADC is then `idle`. After `latest` returns `DmaTransferFailed` the hardware is
  stopped and `Continuous.stop` only hands the ADC back.
- External triggers start on the rising edge only (RM §12.2.3); the SDK's `ADC_Init` sets the
  trigger source without `EXTTRIG`, so the driver sets both or neither.
- Internal channels: the same rules hold in every call that converts (`read`, `scan`,
  `start_continuous`), for every channel in its sequence:
  - An internal channel without a prior `enable_internal` is `InvalidConfig`.
  - Choose the smallest `SMP` setting that satisfies the temperature sensor and Vrefint
    sampling requirements at the current ADCCLK (RM §12.2.6, DS V2.7 Tables 4-5, 4-28 and 4-30).
  - While `TSVREFE` forces the buffer on, the call raises every channel's `SMP` to at least
    `c7_5` (RM §12.3.2 `BUFEN` note 2).
  - `TSVREFE` 0→1 needs a setup time (RM §12.2.6 note) for which neither the RM nor DS V2.7 gives
    a figure. `enable_internal` waits the fixed interval before returning. Abort recovery also
    waits if the internal channels are enabled. The provisional delay follows the bench
    settle sweep and exceeds the ADC's tSTAB (DS V2.7 Table 4-27).
- `temperature_c` follows the SDK (`TempSensor_Volt_To_Temper`, `ch32v20x_adc.c`):
  T = T_ref − ((V − V_ref) × 10 + 21) / 43 in integer mV and °C, where the factory word at
  0x1FFFF720 holds V_ref (mV) in its low half-word and T_ref (°C) in its high half-word, and 4.3
  mV/°C (`k = 43`) is the typical Avg_Slope of DS V2.7 Table 4-30. The sensor has a negative
  temperature coefficient (DS V2.7 Table 4-30, "Average slope (negative temperature
  coefficient)"): the voltage falls as temperature rises. RM §12.2.6 writes
  ((V_SENSE − V25) / Avg_Slope) + 25, which gives the right sign only with Avg_Slope taken as
  negative and assumes a 25 °C reference; the driver follows the datasheet's sign and the SDK's
  reference word. The datasheet gives ±12 °C after software calibration (DS V2.7 Table 4-30
  ATSC), so the result is for trends, as RM §12.2.6 says.

### Calibration offset (SDK, undocumented)

The SDK's `Get_CalibrationValue` (`ch32v20x_adc.c`) repeats `RSTCAL`/`CAL`, sorts
the codes and derives a signed offset using the variant's reference rules. The SDK's
ADC examples add it to each raw result. The RM says
only that the calibration code is stored in `RDATAR` (RM §12.2.2 item 4). The driver mirrors the
SDK offset behind `Config.sdk_offset`, bounded and clamped to 0..4095, and the bench compares
Vrefint with and without it. Whether it defaults on is listed under Open questions.

### Design tables: ADC with DMA

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `off` | powered down | reset, `deinit` | `init` | foreground |
| `stabilising` | ADON=1, waiting tSTAB | `init` | tSTAB elapsed | foreground |
| `calibrating` | RSTCAL, then CAL | `init` | CAL clear, or Timeout → `off` | foreground |
| `idle` | powered, no conversion | calibration, end of `read`/`scan`, `Continuous.stop` | `read`, `scan`, `start_continuous` | foreground |
| `single` | one regular conversion | `read` | EOC, or Timeout → `idle` after ADON cleared, tSTAB, ADON set | foreground |
| `scan_dma` | SCAN, DMA normal mode | `scan` | DMA TCIF → `idle` after `EN`, then `DMA` cleared; Timeout or TEIF → abort sequence (Rules) → `idle` | foreground |
| `continuous_dma` | SCAN+CONT, DMA circular | `start_continuous` | `Continuous.stop`; TEIF seen by `latest` or `stop` → abort sequence → `stopped` | foreground (`Continuous`); hardware writes the ring |
| `stopped` | powered, no conversion, DMA off | `latest` or `stop` returning `DmaTransferFailed` | `Continuous.stop` (hands the ADC back, `idle`) | foreground (`Continuous`) |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | foreground | foreground | single owner; `Continuous` holds the ADC while running |
| ring buffer | DMA | foreground (`latest`, by copy) | `HTIF`/`TCIF` cleared before the `CNTR` read; the flag of the half holding the position set after the copy → `Overrun`, copy discarded |
| `has_pass` | `latest` | `latest` | single owner (`Continuous`); replaces `HTIF` as the first-pass latch |
| `offset` | `init` | conversions | written once |
| shared `ADCPRE` | first ADC `init` | both ADC units | critical section, fixed while either ADC is claimed |
| internal channels enabled and settled | `enable_internal` | `read`, `scan`, `start_continuous`, recovery | single owner |
| `claimed` | `init` (set), `deinit` (clear) | `init` | critical section |

| Event | `single` | `scan_dma` | `continuous_dma` | Cleared |
| --- | --- | --- | --- | --- |
| EOC | result ready | consumed by DMA | consumed by DMA | before each `read` start: `EOC` written 0 and `RDATAR` read once; after: by the `RDATAR` read (RM §12.3.1) |
| EOC after `stop` (conversion in flight) | n/a | n/a | latched, no DMA consumer | by `Continuous.stop` after DMA is off: `EOC` written 0, `RDATAR` read |
| DMA HTIF | n/a | ignored | first half complete: sets `has_pass` once; set after `latest` step 2 while the position was in the first half (the second being copied) → `Overrun` | before arming (`scan`, `start_continuous`); by `latest` step 2 (`CHTIFx`) |
| DMA TCIF | n/a | done | second half complete: sets `has_pass` once; set after `latest` step 2 while the position was in the second half (the first being copied) → `Overrun` | before arming; by `latest` step 2 (`CTCIFx`) |
| DMA TEIF | n/a | `DmaTransferFailed` after the abort sequence | `DmaTransferFailed` from `latest` or `stop` after the abort sequence | before arming; `CGIFx` in the abort sequence |
| deadline passes | n/a | `Timeout` after the abort sequence | n/a (no deadline) | n/a |

| Call | `off` | `idle` | `single` | `scan_dma` | `continuous_dma` | `stopped` |
| --- | --- | --- | --- | --- | --- | --- |
| `init` | run | `Busy` (claimed) | `Busy` | `Busy` | `Busy` | `Busy` |
| `read`, `scan`, `start_continuous` | compile-time unavailable (no handle) | run | n/a (blocking) | n/a (blocking) | unavailable: `Continuous` holds the handle | unavailable |
| `Continuous.latest` | n/a | n/a | n/a | n/a | run | `Stopped`, with no second transfer-error report |
| `Continuous.stop` | n/a | n/a | n/a | n/a | run | run (hands back) |
| `deinit` | n/a | run | n/a | n/a | unavailable: `stop` first | unavailable: `stop` first |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| ADCCLK maximum | 14 MHz | RM §12.2.2 item 2, DS V2.7 Table 4-27 | `init` divider |
| conversion time | Configured sample time plus the conversion overhead at current ADCCLK | RM §12.2.2 item 5 | `single` and `stop` waits with margin |
| sample time choices | Encoded sample times and buffered-input minimum | RM §12.3.4, §12.3.2 `BUFEN` note 2 | `SampleTime`, `InvalidConfig` |
| ADON before CAL | Datasheet and RM stabilization requirements at current ADCCLK | RM §12.2.2 item 4 | `init` |
| tSTAB | ADC stabilization time | DS V2.7 Table 4-27 | `init` |
| tCAL | Calibration time at the configured ADCCLK with margin | DS V2.7 Table 4-27 | `init` |
| internal channel sampling | Required channel sampling time at configured ADCCLK | RM §12.2.6, DS V2.7 Tables 4-5, 4-28, 4-30 | Internal channel reads and scans |
| `TSVREFE` setup time | Provisional delay from the QT Py settle sweep | RM §12.2.6 and `selftest_adc` protocol | `internal_settle_us` |
| Vrefint | 1.17-1.23 V | DS V2.7 Table 4-5 | self-test range |
| temperature sensor | Avg_Slope 3.8/4.3/4.7 mV/°C (negative coefficient), V25 1.34/1.40/1.46 V, ±12 °C after calibration | DS V2.7 Table 4-30 | `temperature_c`, self-test range |
| temperature reference | V_ref (mV) low half-word, T_ref (°C) high half-word of 0x1FFFF720 | SDK `TempSensor_Volt_To_Temper` (not in the RM or DS V2.7) | `temperature_c` |

## Timers

### API sketch

```zig
pub const Instance = enum { tim1, tim2, tim3, tim4, tim5, tim6, tim7, tim8, tim9, tim10 };
pub const Error = error{ OutOfRange, ChannelUnavailable, Timeout, Busy, Overcapture, ClockUnavailable,
                         DmaTransferFailed, DmaBoundary };

pub fn Timer(comptime t: Instance) type {   // compile error: absent on the chip, or TIM2 owned by hal.time
    fn init(base: struct { prescaler: u16, period: Counter, // u32 for 32-bit TIM5
                           mode: CountMode = .up }) Error!@This(); // claims the timer: Busy
    fn init_frequency(hz: u32, resolution: u32) Error!@This(); // claims; picks PSC/ARR from CK_INT
    fn deinit(self) void;                               // stops the counter, releases the claim
    fn configure_outputs(self, cfg: OutputConfig) Error!void; // shared advanced-timer BDTR
    fn set_outputs_enabled(self, enabled: bool) Error!void;
    fn pwm(self, ch: Ch, cfg: PwmConfig) Error!void;   // OCxM PWM1/2, OCxPE, ARPE, UG
    fn compare(self, ch: Ch, mode: CompareMode, value: Counter) Error!void;
    fn set_compare(self, comptime ch: Ch, value: Counter) Error!void; // effect at the next update
    fn capture(self, ch: Ch, cfg: CaptureConfig) Error!void; // source .direct/.indirect/.trc, edge, filter, prescaler
    fn read_capture(self, ch: Ch, timeout) Error!Counter;   // CCxIF, overcapture → error.Overcapture
    fn capture_dma(self, comptime ch: Ch, comptime dma: DMA_Channel, staging: []Counter, timeout) Error!CaptureResult; // reference followed by samples
    fn encoder(self, mode: enum { ti1, ti2, ti12 }, filter: u4) Error!void;
    fn master(self, trgo: enum { reset, enable, update, cc1, oc1ref, oc2ref, oc3ref, oc4ref }) Error!void;
    fn slave(self, comptime trigger: Trigger, mode: enum { disabled, reset, gated, trigger, external_clock }) Error!void;
    fn burst_dma(self, comptime dma: DMA_Channel, first: Reg, count: u5, data: []const u16,
                 timeout) Error!void;                   // update-driven write
    fn burst_read_dma(self, comptime dma: DMA_Channel, first: Reg, count: u5, data: []u16,
                      timeout) Error!void;              // update-driven read
    fn start(self) void; fn stop(self) void; fn count(self) Counter;
};
```

`Trigger.itr(n)` resolves to the source timer at comptime from RM §14.3.10 Table 14-2 and RM §15.3.8
Figure 15-2, ITR0..ITR3 in order:

| Slave | ITR0 | ITR1 | ITR2 | ITR3 | Source |
| --- | --- | --- | --- | --- | --- |
| TIM1 | TIM5 | TIM2 | TIM3 | TIM4 | RM §14.3.10 Table 14-2 |
| TIM8 | TIM1 | TIM2 | TIM4 | TIM5 | RM §14.3.10 Table 14-2 |
| TIM9 | TIM10 | TIM5 | TIM6 | TIM7 | RM §14.3.10 Table 14-2 |
| TIM10 | TIM9 | TIM2 | TIM4 | TIM5 | RM §14.3.10 Table 14-2 |
| TIM2 | TIM1 | TIM8/USB/ETH | TIM3 | TIM4 | RM §15.3.8 Figure 15-2 |
| TIM3 | TIM1 | TIM2 | TIM5 | TIM4 | RM §15.3.8 Figure 15-2 |
| TIM4 | TIM1 | TIM2 | TIM3 | TIM8 | RM §15.3.8 Figure 15-2 |
| TIM5 | TIM2 | TIM3 | TIM4 | TIM8 | RM §15.3.8 Figure 15-2 |

TIM2 ITR1 is refused with `ChannelUnavailable` for both `Trigger.itr(1)` and a named TIM8
source. Figure 15-2 lists three possible sources, while RM §10.3.2.2 describes the AFIO bit as
selecting Ethernet PTP or USB SOF. The HAL leaves that remap untouched.

A `slave(.{ .timer = .tim3 })` that the table does not connect, or that names a timer absent on the
chip (Family differences), is a compile error.

### Rules

- Reconfiguration requires CEN=0 and SMS=000. `configure_outputs`, `pwm`, `compare`,
  `capture`, `encoder`, `master` and `slave` return `Busy` if the counter is running.
  They disarm slave mode before confirming CEN is clear. A trigger that raced disarm and
  started the counter leaves the old slave configuration in place and returns `Busy`.
  They install or restore the selected slave mode after the remaining register writes.
  In trigger mode (SMS=110), `stop` disarms SMS before clearing CEN so TRGI cannot restart
  the counter. In every other slave mode it clears CEN first, preserving the clock and
  gating until the counter stops. It reads CEN back and clears it again if set. Interrupts
  are masked throughout. `slave(..., .disabled)` selects TS
  for TRC while keeping the internal counter clock (RM §§15.3.4, 15.4.3, 15.4.8).
- ARR=0 blocks counting (RM §§14.4.14, 15.4.13–14 and 16.4.9). `init` rejects a zero period
  and `init_frequency` requires at least two ticks.
- Enable ARR preload in every timer mode (RM §§14.4.1, 15.4.1, 16.4.1). Initialization issues
  UG to load ARR and PSC. An update that triggers an ARR burst write loads the old preload.
  The next update loads the new period, including on a compare-only or time-base timer.
- PWM follows RM §15.3.5: PWM mode in `OCxM`, `OCxPE=1`, then `UG` before the counter starts. The SDK examples leave `OCxPE` clear; the HAL follows the RM so a duty change never
  produces a glitch period.
- Advanced timers (TIM1/8/9/10) drive no output until `BDTR.MOE` is set (RM §14.3.6, §14.4.18);
  Configure dead time and break through `configure_outputs` with the counter stopped. It writes
  MOE=0 so it cannot replay an MOE that hardware cleared on break. Use `set_outputs_enabled(true)`
  to enable or explicitly rearm outputs. PWM, output compare and input capture mode configuration
  require a stopped timer. Change a running PWM duty with `set_compare` so its preload takes
  effect at the next update. PWM configuration validates its compare against the programmed ARR,
  including any pending preload written by a successful or partial DMA burst.
- `CK_INT` is PCLK1 for general timers and PCLK2 for advanced ones (RM §15.2.2 item 4), doubled
  when the APB prescaler is not 1 (RM §3.3.1 clock tree; `time.zig:init` already applies it).
- Polled capture clears CCxIF and CCxOF with CCxE already enabled. It checks the deadline on
  both sides of observing CCxIF and freezes the latch before taking the terminal status.
  Consume a frozen CCR once even on error, which clears CCxIF (RM §15.4.5). Report a confirmed
  CCxOF before timeout and clear it once after recording it.
- Validate the staging range, width and transfer count, and reserve the DMA channel
  before touching the capture registers, as for both burst directions. A busy channel
  returns `Busy` with the timer and its pending flags untouched. Check the deadline
  under the interrupt mask before any DMA or timer writes. If already expired, release the software reservation
  and return `Timeout` with hardware and staging untouched.
- Enter capture DMA with CCxE gated and CCxDE off. Select capture-event DMA requests
  (`CTLR2.CCDS` = 0, RM §14.4.2, §15.4.2) before anything else, since an inherited `CCDS` = 1
  routes requests from update events. Clear CCxIF and CCxOF, arm normal-mode
  DMA for exactly `staging.len` words (the requested measurements plus the reference word;
  at least one measurement, so `staging.len` >= 2), and enable CCxDE. Under
  the interrupt mask recheck the deadline immediately before reopening CCxE. If it
  expires during setup, use the ordinary timeout teardown and restore armed idle.
  The first capture is a phase reference. Return the following words as measurements.
  Compute measured intervals between returned samples. `CCDS` is shared by every channel
  of a timer, so capture DMA returns `Busy` without writing `CCDS` if another channel of the
  same timer has its CCxDE set. That check runs with the staging validation, before the
  DMA reservation, so a rejected call reserves and writes nothing. The reference slot records the
  start of the capture sequence. The result exposes that mandatory reference and the
  following sample slice directly.
- Each capture poll reads DMA `CNTR`, then timer `INTFR`, once each in that order.
  RM V2.5 §11.2.1 puts the destination store before the count decrement. Decide
  from that pair. A DMA transfer error sampled with words outstanding returns
  `DmaTransferFailed` first: after it no DMA read consumes CCxIF, so a later CCxOF is its
  consequence, not an input overrun. Otherwise a sampled CCxOF returns `Overcapture`
  whether or not words are outstanding. A zero count with CCxOF clear is success, including when the deadline
  has been reached. With words outstanding and CCxOF clear, return `Timeout` if
  the deadline has been reached. Otherwise report a sampled DMA transfer error
  or continue polling. CCxOF stays sticky through the verdict poll. A flag already
  set at the zero-count poll is conservatively treated as overcapture because its
  assertion cannot be dated relative to the store; the caller retries. The driver's poll loop runs
  back to back, so what the caller controls is how long interrupts may preempt the call
  relative to the input's edge spacing. A later flag cannot change the
  verdict. RM V2.5 §14.3.1, §14.4.5, §15.3.1 and §15.4.5.
- On success or an active error, gate CCxE, stop DMA and disable CCxDE. Clear old
  CCxIF and CCxOF while still gated, clear the owned DMA flags, release the DMA
  reservation and restore the prior request source and CCxE with CCxDE off.
  Teardown only restores armed idle. A new capture may latch on reopening.
  On success return a `CaptureResult` holding the reference word and the slice of
  measurements that follows it. On error, staging may contain a
  partial DMA prefix. RM V2.5 §11.3.2–§11.3.3, §14.4.4–§14.4.5,
  §14.4.9, §15.4.4–§15.4.5 and §15.4.9.
- Timer DMA requests come from RM §11.2.3 Tables 11-2 through 11-6. TIM5 on V20x_D8/D8W
  uses DMA1, including channel 8 for updates. The DMA1 API rejects channel 8 at compile time on
  V20x_D6 even though the shared SVD includes its registers. On V30x TIM5–10 use DMA2 (including the extended
  flag registers for channels 8–11). Capture uses the full counter width, including word DMA on
  32-bit TIM5. Basic TIM6/7 have update requests and no capture or burst registers;
  `capture_dma` and `burst_dma` check the channel at comptime as `dma.zig:Peripheral` does today,
  apply the DMA1 boundary rule (Invariants) to `out` and `data` at run time, and clear the
  channel's DMA flags before arming.
- Burst DMA uses `DMACFGR` `DBA` (first register) and `DBL+1` transfers through `DMAADR`
  (RM §14.4.19-14.4.20, §15.4.23-15.4.24), driven by the update DMA request (`UDE`): each update
  moves `count` registers, so `data.len` is a nonzero multiple of `count`, else `OutOfRange`.
  Read ranges exclude reserved registers, write-only SWEVGR and the DMA window's own
  control/data registers.
  Write ranges are limited to consecutive ARR, RPTCR (advanced timers) and CCR1–CCR4.
  The general-timer slot for RPTCR is reserved and cannot be crossed. Control and mode
  registers are rejected with `OutOfRange` so a burst cannot disable preloads or alter
  channel semantics. Before arming DMA, reject a zero ARR word or any RPTCR word exceeding
  the 8-bit REP field (RM §14.4.13) with `OutOfRange`. Validate every burst in the buffer.
- `set_compare` and CCR burst writes require an output channel with OCxPE set by `pwm` or
  `compare`. They return `ChannelUnavailable` for a reset channel, an output without preload,
  or an input-capture latch, including an encoder channel.
- Burst teardown (Invariants, no DMA write after return): after setup, on any exit,
  clear DMA `EN`, then `UDE`, then the channel's DMA flags with `CGIFx`, and release
  the DMA reservation. A timed-out `burst_dma` can leave a mix of old and new
  register values from `first` onward.
- Encoder mode per RM §15.3.7 counts the edges named by the mode: `.ti1` uses SMS=010, `.ti2`
  uses SMS=001, and `.ti12` uses SMS=011. The counter wraps at `ATRLR`, so `count` is modular and
  the caller extends it.
- Debug freeze: `debug_freeze(.{ .tim1 = true, ... })` sets the timer bits of `DBGMCU_CR`
  (`TIM1_STOP`..`TIM8_STOP` b12-b19, `TIM9_STOP` b22, `TIM10_STOP` b23; b20/b21 are `CAN1_STOP` and
  `CAN2_STOP`, RM §34.2.1) with a read-modify-write; the SDK's `DBGMCU_Config(ENABLE)` overwrites
  the CSR (`ch32v20x_dbgmcu.c`), clearing other freeze bits.

The HAL installs no timer interrupt: `read_capture` is polled. `capture_dma` and `burst_dma` share
a state machine with the hardware (the DMA channel and the timer's request), so they get tables. A
later interrupt-driven capture API gets its own.

### Design tables: timer DMA

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `idle` | counting or stopped, no DMA request enabled. A configured capture channel is armed with CCxE set | `init`, end of `capture_dma`/`burst_dma` | First hardware write after validation, reservation and deadline check | foreground |
| `capture_dma` | Gate capture during setup. After reopening CCxE, requests move `CHxCVR` into staging with a leading phase-reference word | First hardware write after capture admission | Success, CCxOF, `Timeout` after setup starts, or TEIF. Teardown restores armed `idle` | foreground and DMA writes to staging |
| `burst_dma` | After DMA setup and `UDE=1`, each update moves `count` half-words between `data` and the registers from `first` | First DMA write after burst admission | TCIF, `Timeout` or TEIF → abort sequence → `idle` | foreground; hardware reads or writes `data` |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `staging`, `data` | DMA (capture, burst read) or foreground (burst write) | foreground after return, DMA | DMA `EN` cleared, then the request bit, before every return |
| `claimed` | `init`, `init_frequency` (set), `deinit` (clear) | `init`, `init_frequency` | critical section |
| Capture gate, request source and flags | Capture foreground and timer hardware | Foreground and DMA | Preserve on admission failure. Restore CCxE and request source with CCxDE off after stopping DMA and clearing old status |
| `DMACFGR` | `burst_dma` | hardware | written in burst setup after DMA admission, before `UDE` is set |

| Event | `idle` | `capture_dma` | `burst_dma` | Cleared |
| --- | --- | --- | --- | --- |
| Busy DMA, `CCDS` conflict or expired before arm | Return `Busy`, `Busy` or `Timeout`, respectively. Leave hardware and staging untouched | n/a | n/a | No flags cleared |
| First capture | May latch with CCxE set. No DMA | Store in the phase-reference slot. Return measurements from the following slots. | n/a | CCxIF by the DMA read |
| CCx edge (DMA request) | No DMA request | DMA reads `CHxCVR`, which clears `CCxIF` (RM §15.4.5) | n/a | by the DMA read |
| `CCxOF` | Leave latched until admitted setup or polled consumption | Return `Overcapture` if the poll samples it set, even at zero count or on expiry. Teardown status cannot change the verdict. | n/a | with capture gated before arming and after observation at exit (`TIMx_INTFR` mask) |
| update (DMA request) | No DMA request | n/a | one burst of `count` transfers | hardware |
| DMA HTIF | n/a | ignored | ignored | `CGIFx` before arming and at exit |
| DMA TCIF | n/a | Use zero `CNTR` followed by clear CCxOF for success, even at expiry. Return `Overcapture` if the sampled CCxOF is set. | done: exit sequence | `CGIFx` before arming and at exit |
| DMA TEIF (hardware cleared `EN`) | n/a | Return `DmaTransferFailed` if sampled in a poll with words outstanding, ahead of CCxOF and expiry. Restore armed idle | Stop burst and return `DmaTransferFailed` | `CGIFx` at exit |
| deadline passes | Use the expired-before-arm rule | Decide from that poll with the verdict rule: a sampled TEIF with words outstanding means `DmaTransferFailed`, otherwise a sampled CCxOF means `Overcapture`. With CCxOF clear, zero count means success and an outstanding count means `Timeout`. Restore armed idle. | abort sequence, `Timeout` | n/a |

| Call | `idle` | `capture_dma` | `burst_dma` |
| --- | --- | --- | --- |
| `capture_dma` | Admit only an armed channel. Validate staging, return `Busy` if another channel of the timer has CCxDE set, then reserve DMA, all before writes | n/a (blocking) | n/a (blocking) |
| `burst_dma`, `burst_read_dma`, `read_capture` | run | n/a (blocking) | n/a (blocking) |
| `pwm`, `capture`, `compare`, `encoder`, `master`, `slave` | disarm slave mode before reconfiguring, `Busy` if counting | n/a (blocking) | n/a (blocking) |
| `set_compare`, `set_outputs_enabled`, `start`, `stop`, `count` | run | n/a (blocking) | n/a (blocking) |
| `configure_outputs` | run if advanced and stopped, `Busy` while counting, otherwise `ChannelUnavailable` | n/a (blocking) | n/a (blocking) |
| `init`, `init_frequency` | `Busy` (claimed) | `Busy` | `Busy` |
| `deinit` | run | n/a | n/a |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Capture latency | One extra edge of latency for the phase reference when opening produces no capture | Input signal and staging contract | Caller's `timeout` |
| DMA service | Arbitration has no fixed service bound specified here | RM V2.5 §11.2.1 | An edge that overtakes service can cause overcapture |
| Input edge spacing at completion | If no new capture is pending at the last store, edges spaced farther apart than the worst-case interval from that store to the final poll prevent a late collision. For a bound independent of phase, include the interval from the last CCR read to its store as well. | RM V2.5 §11.2.1, §14.3.1, §15.3.1 | At most one new capture between the last CCR read and final status. Include preemption in the poll bound |
| burst length | Encoded `DBL+1` length, with the advanced-timer limit also applied to general timers | RM §14.4.19, §15.4.23 | `count` range, `OutOfRange` |

| Clause | Rule | Verification case |
| --- | --- | --- |
| Capture admission contract | Busy DMA, a `CCDS` conflict and expiry before arm preserve timer flags, timer configuration, DMA reservation and staging | Seed pending capture flags and compare state across all three rejections |
| Capture verdict at deadline | Sample count then CCxOF. Later flags leave the result unchanged | Expiry at zero count with clear flag, and at outstanding count with clear or set flag. Inject a later collision in each trace |
| Capture teardown contract | Success and active errors restore armed idle and release DMA | Retry immediately after success, Overcapture, active timeout and DMA failure |
| RM V2.5 §14.3.1, §15.3.1 and the board observation below | High input at opening can latch immediately. The opening timestamp occupies the reference slot and later serviced edges supply measurements. | Arm while TRC is high |
| RM V2.5 §14.3.1, §15.3.1 | Low input at opening with no latch leaves the reference slot empty until the first capture edge. The following edges supply measurements. | Arm while TRC is low |
| RM V2.5 §11.2.1, §14.3.1, §15.3.1 | An edge inside the opening DMA service interval becomes the reference if it is the first capture. If an opening capture is already pending and the edge arrives before its CCR read, CCxOF marks the collision. | Edge near opening with and without a pending latch |
| RM V2.5 §11.2.1, §14.4.5, §15.4.5 | A collision before the last store leaves CCxOF set even if count reaches zero. A collision after the last store and before the final poll also returns `Overcapture`. A collision after that poll cannot change the returned words. | Inject collisions before the last store, after the store before the final poll, and after the poll |

## Flash

### API sketch

```zig
pub const erased_halfword: u16 = 0xE339;      // RM §32.5.7 note
pub const erased_word: u32 = 0xE339E339;
pub const page_size = 256;
pub const block_size = 32 * 1024;             // BER32
pub const Error = error{ OutOfRange, Misaligned, Overlap, Locked, WriteProtected, Busy,
                         VerifyFailed, Timeout, EnhancedReadActive, ClockTooFast, ClockUnconfigured };

pub const Region = struct {
    pub fn init(start: u32, len: u32) Error!Region; // claims the controller (Busy); page-aligned,
                                                    // inside the part's flash, outside the running image
    pub fn erase_page(self, offset: u32) Error!void;
    pub fn erase_block(self, offset: u32) Error!void;           // 32 KB
    pub fn program_page(self, offset: u32, data: *const [page_size]u8) Error!void;
    pub fn read(self, offset: u32, out: []u8) Error!void;       // OutOfRange, Busy, ClockUnconfigured
    pub fn deinit(self) Error!void;                             // finishes a timed-out cleanup, releases
};
```

The accepted range ends at the part's program/erase limit from the Family differences table: on
the V203 parts `FLASH_BASE` + 224 KB, since R0WAIT plus the non-zero-wait area is 224 KB
(DS V2.7 Table 2-1 note 1). So a V203x6 can use flash past its nominal 32 KB, and a V203RB is not
offered the SDK's `+0x78000` (480 KB), which is past the part. Parts whose datasheet is not read
accept only the nominal size from the chip definition. Only the zero-wait part runs code at full
speed (RM §32.2.1 note); its size is the Flash column of DS V2.7 Table 2-1 (note 1). The erased
value `0xE339`, not `0xFF`, is exported so a store above it (kv-store) can test for "erased"
correctly.

### Rules

- Unlock (RM §32.5.6 steps 1-2, §32.5.2, §32.5.5): write `KEY1`, `KEY2` to `KEYR` only if `LOCK`
  reads 1, then to `MODEKEYR` only if `FLOCK` reads 1. A wrong sequence locks the controller until
  reset with a bus error, so each pair of key writes runs with interrupts masked and nothing
  between them. The driver checks the deadline with interrupts masked before preparing
  the controller, submitting each buffer word and issuing the start write. It polls readiness
  with interrupts enabled. A timeout may still require safe cleanup of preparation that
  started in time.
- If enhanced read mode is active, exit it first (clear `EHMOD`, set `RSENACT`, RM §32.3 note 1); `EHMODS` still
  set afterwards is `EnhancedReadActive`.
- Flash access clock ≤ 60 MHz (RM §32.4.4 `SCKMOD` note; DS V2.7 Table 4-17 Fprog). The access
  clock is HCLK with `SCKMOD=1` and HCLK/2 with `SCKMOD=0`: DS V2.7 Table 4-17 note 1 says the clock
  comes from HCLK, where RM §32.4.4 names SYSCLK; they agree when the AHB prescaler is 1, and the
  driver follows the datasheet. The driver returns `ClockTooFast` when the access clock exceeds
  60 MHz and leaves `SCKMOD` and HCLK alone. It checks the live clock after explicit
  startup configuration, including on bare targets. RM §32.1 note 2 also asks for HCLK/2 around user and
  vendor word access above 120 MHz SYSCLK; option bytes are out of scope.
- Fast page program (RM §32.5.6): wait BSY clear, clear `EOP` and `WRPRTERR`, set `FTPG`, write every word in the page, each after `WRBSY` clears, `PGSTRT`, wait BSY, check `EOP`/`WRPRTERR`, clear `EOP`, clear
  `FTPG`, read back. The driver requires a terminal flag with BSY clear after issuing a command.
  This also covers the interval before BSY is first visible. Each WRBSY wait permits interrupts.
  Only the deadline check and individual buffer write are masked.
- Fast erase (RM §32.5.7): clear `EOP` and `WRPRTERR`, `FTER` (256 B) or `BER32` (32 KB),
  `FLASH_ADDR`, `STRT`, wait BSY, check flags, read back for `erased_word`.
- While BSY is set no flash register may be written (RM §32.5.3 note).
- No software reset while BSY or WRBSY is set. On the QT Py CH32V203, a software reset issued right after a fast
  program's PGSTRT left the chip off the bus: the program still completed, D+ never pulled up again, the reset
  button (a system reset, as an IWDG expiry is, RM §3.2.2) did not end it, and only removing power did.
  `power.software_reset` masks interrupts, waits in `flash.wait_idle` until both flags are clear and a command the
  driver launched has set its terminal flag (BSY may not be visible yet right after STRT or PGSTRT, as the cleanup
  rule below says), and then resets through PFIC_CFGR (RM §9.5.4.5); `uf2_loader.reboot_to_loader` and the self-tests reset through it. The wait
  needs no time base, so a panic can use it, and counts polls: at least ten times the block erase budget at the
  family's fastest clock. A controller still busy then is outside the datasheet's times, and the reset follows
  anyway, so that an application without a watchdog still restarts. Resets that are not software resets (an IWDG
  or WWDG expiry, a brown-out, the reset button) are not covered.
- When the flash driver is linked, the linker requires every executable section and its
  supporting image data to fit in R0WAIT (RM §32.2.1 note). This covers the startup vectors,
  every ISR, compiler helpers, Debug error tracing and literal pools. The bound is the
  smallest configured R0WAIT size for the target, conservatively 32 KiB where the minimum is
  unverified. Only `selftest_flash` opts out, using the explicit linker symbol
  `ch32v_flash_bench_allow_past_r0wait` for its beyond-R0WAIT handler. The linker
  compares the executable and initialized image ends with the fixed chip boundary
  `0x08000000 + r0wait_size`, including for applications linked after a bootloader.
- Interrupts stay enabled while BSY is set. With the whole-image R0WAIT linker assertion
  in force, the TIM2 vector, ISR and anything it fetches or calls remain in R0WAIT.
  On the QT Py CH32V203, the `selftest_flash` TIM3 handler in R0WAIT kept executing
  during busy erase. This placement bound admits page program, page erase and block
  erase in TIM2 mode, subject to ordinary interrupt-service admission. A software
  deadline does not bound a fetch stall. The flash stall bench bypasses the assertion
  to exercise code beyond R0WAIT, so that image selects `timebase = .systick`.
- Use the datasheet page-operation budget with margin. The RM and V203 datasheet do
  not give a block erase duration. Derive the provisional block budget from the
  sector estimate and measure it with the `selftest_flash` protocol (DS V2.7 Table 4-17).
- Check the deadline under the interrupt mask immediately before unlock key pairs,
  enhanced-read exit, mode and address writes, word submission and command launch.
  Completion sampled after the deadline yields `Timeout`. Re-lock (`LOCK`, `FLOCK`)
  whenever cleanup is safe. Do not write the controller with BSY or
  WRBSY set. After issuing STRT or PGSTRT, also require a terminal EOP or WRPRTERR flag before
  cleanup, even if BSY has yet to assert. A timeout that leaves the controller outstanding
  retains the mode, claim and pending state. The next erase, program or deinit puts cleanup
  under the deadline for that call. Read returns `Busy` until cleanup
  can finish immediately. The bench keeps its handle if deinit times out and retries on
  the next CDC command.
- The write-protect unit is stated twice and differently: RM §32.1 note 1 says 4 KB (32 pages),
  RM §32.4.7 says 4 KB (16 pages). 4 KB / 256 B is 16 pages; the driver reads `FLASH_WPR` per 4 KB
  and returns `WriteProtected` before starting. Bits 0–30 each cover one 4 KB sector. Bit 31
  covers sectors 31–119 (RM §32.6).

### Design tables: flash program and erase

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `locked` | nothing | reset, end of every call except a timeout with cleanup pending | unlock sequence | foreground |
| `unlocked` | nothing | `KEYR`+`MODEKEYR` keys (interrupts masked per key pair) | `FTPG`/`FTER`/`BER32` | foreground |
| `filling` | taking page data, `WRBSY` per word | `FTPG` | last word accepted | foreground |
| `busy` | programming or erasing, BSY=1 | `PGSTRT` or `STRT` | BSY falls, or Timeout → `timed_out` | hardware |
| `checking` | nothing | BSY clear | flags + read-back done → `locked` | foreground |
| `timed_out` | command may still be outstanding; unlocked, mode bit set, `cleanup_pending` | `Timeout` in `busy` | the next `erase_*`, `program_page` or `deinit`: controller idle with terminal flag for a launched command, mode bit cleared, re-locked → `locked` | foreground (next call) |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `in_progress` flag | the calling context | any context | set at entry by an atomic swap; a second caller (an ISR) gets `Busy` |
| `claimed` | `Region.init` (set), `Region.deinit` (clear) | `Region.init` | critical section; one `Region` at a time |
| `command_pending` | start and terminal completion | cleanup | `in_progress` |
| `cleanup_pending` | the call that timed out (set), the next call (clear) | every call | `in_progress` |
| `FLASH_CTLR` mode bits | the call holding `in_progress` | hardware | `in_progress`; key pairs masked |
| target page | hardware | foreground (read-back) | BSY clear before read |

| Event | `filling` | `busy` | `checking` | Cleared |
| --- | --- | --- | --- | --- |
| WRBSY falls | write next word | impossible | impossible | hardware |
| BSY falls with terminal flag | impossible | → `checking` | n/a | hardware |
| EOP | impossible | success candidate | must be set | write 1 once after sampling a terminal status, including during timed-out cleanup, or before starting if stale |
| WRPRTERR | possible on a protected address | → `WriteProtected` | report | write 1 once after sampling the error, including during timed-out cleanup, or before starting if stale |
| command still outstanding at deadline | n/a | `Timeout`, → `timed_out`: no register written, the next call finishes the cleanup | n/a | by the next call (`cleanup_pending`) |
| interrupt during the call | runs (fetch may stall while BSY) | runs (fetch may stall) | runs | n/a |

| Call | `locked` | `timed_out` (no call in progress) | any other phase |
| --- | --- | --- | --- |
| `Region.init` | run, or `Busy` while a `Region` is claimed | `Busy` (claimed) | `Busy` |
| `erase_page`, `erase_block`, `program_page` | run | cleanup under the operation deadline, then run | `Busy` (an ISR calling while a foreground call is in progress) |
| `read` | run | `Busy` while cleanup must wait, else cleanup, then run | `Busy` |
| `Region.deinit` | run | cleanup first (`Timeout` while outstanding; the claim is kept) | `Busy` |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| page | 256 B, programmed as 64 words | RM §32.5.6 | `program_page` |
| block erase | 32 KB | RM §32.5.7 | `erase_block` |
| flash access clock | ≤ 60 MHz | RM §32.4.4 `SCKMOD`, DS V2.7 Table 4-17 | `ClockTooFast` |
| page program | Datasheet typical duration with margin | DS V2.7 Table 4-17 | `program_page` |
| page erase | Datasheet typical duration with margin | DS V2.7 Table 4-17 | `erase_page` |
| sector erase | Datasheet typical duration | DS V2.7 Table 4-17 | Provisional block budget |
| block erase budget | Sector-based estimate until characterized | DS V2.7 Table 4-17 and `selftest_flash` protocol | `erase_block` |
| ISR execution while flash is busy | TIM2 admission requires the whole-image R0WAIT assertion. The bench bypass requires SysTick | linker assertion in `port/wch/ch32v/src/linker/flash.ld` and QT Py `selftest_flash` | page program, page erase and block erase |
| TIM2 rollover service | Service every wrap before the update latch can lose it | RM V2.5 §15.4.5 and the selected timer period | TIM2 admission |

## Watchdogs and reset cause

### API sketch

```zig
pub const iwdg = struct {
    pub fn start(cfg: struct { timeout_us: u32, bound: enum { at_least, at_most } })
        error{ OutOfRange, Timeout, Busy, VerifyFailed, ClockUnconfigured }!void;       // claims until reset; PR + RL from the LSI bounds
    pub fn feed() void;                                              // 0xAAAA
};
pub const wwdg = struct {
    pub fn start(cfg: struct { prescaler: u2, window: u7, counter: u7 })
        error{ OutOfRange, Busy, ClockUnconfigured }!void;            // claims until reset
    pub fn feed(counter: u7) error{ TooEarly, OutOfRange }!void; // refuses outside the window
    pub fn take_early_warning() error{ClockUnconfigured}!bool; // EWIF
};
pub const ResetCause = packed struct { pin, por, software, iwdg, wwdg, lockup: bool };
pub fn reset_cause() ResetCause;   // RCC_RSTSCKR bits 26-30, EXTEN_CTR.LKUPRST
pub fn clear_reset_cause() void;   // RMVF, then LKUPRST write-1
```

### Rules

- Both watchdog starts require Ready and return `ClockUnconfigured` before it,
  before changing clocks, claiming an instance, or writing the peripheral. Untimed
  feeds and reset-cause read and clear use only their register-access prerequisites.
  They remain available before Ready. Reading and clearing the early-warning flag
  through `take_early_warning` requires Ready.
- IWDG: `0x5555` unlocks `PSCR`/`RLDR`, `0xCCCC` starts and `0xAAAA` feeds.
  Compute the timeout from reload, prescaler and the LSI rate (RM §7.2.1, §7.3).
  Use the fastest specified LSI for `at_least` and the slowest for `at_most`
  (DS V2.7 Table 4-14). Use the conservative V203x6/x8 range for parts without
  qualified bounds. Requests exceeding the representable minimum return `OutOfRange`.
- A second `iwdg.start` or `wwdg.start` returns `Busy` (one owner, Invariants): neither watchdog
  can be stopped once running, so the claim lasts until reset.
- Use the IWDG startup budget for oscillator stabilization and the pre- and post-write
  update waits (DS V2.7 Table 4-14, RM §7.3.4). On expiry return `Timeout` and report
  the RCC/IWDG status in the bench protocol. Wait for idle update flags before
  programming, then wait for PVU and RVU and read back both settings using the
  register accesses in RM §7.3 Table 7-1. Request reload and issue the start key
  only after verification. Return promptly after arming.
- IWDG cannot be stopped once started (RM §7.2.1) and keeps running in stop and standby.
- WWDG: 7-bit counter decremented every 4096 × 2^WDGTB PCLK1 cycles; reset when T6 falls or when
  the counter is written outside the window (RM §8.2.1, §8.3). A feed is allowed only while the
  counter is below `W` and above 0x3F (RM §8.3.2 `W` description). `feed` reads the counter and
  returns `TooEarly` instead of writing when it is at or above `W`. A written value with T6 = 0
  resets at once (RM §8.2.1 note), so `feed` and `start` return `OutOfRange` for a `counter` below
  0x40, and `start` returns `OutOfRange` for a `window` below 0x41 (no counter value could be fed).
- `WDGA` and `EWI` clear only on reset (RM §8.3.1, §8.3.2); `EWIF` is cleared by writing 0
  (RM §8.3.3). `start` clears `EWIF` before it sets `EWI`; `take_early_warning` reads and clears it.
- Reset cause: `WWDGRSTF` b30, `IWDGRSTF` b29, `SFTRSTF` b28, `PORRSTF` b27, `PINRSTF` b26, cleared by
  `RMVF` b24 (RM §3.4.10); lock-up reset sets `EXTEN_CTR.LKUPRST` b7, write 1 to clear
  (RM §33.2.1). RM V2.5 has no low-power-reset flag although RM §3.2.2 lists that reset.
- Debug freeze bits `IWDG_STOP` b8 and `WWDG_STOP` b9 in `DBGMCU_CR` (RM §34.2.1) are set by
  `debug_freeze`, read-modify-write.

### Design table: WWDG window

| Counter value | `feed` | Hardware |
| --- | --- | --- |
| at or above `W` | `TooEarly`, no write | a write here resets (RM §8.2.1) |
| below `W` down to 0x41 | writes `counter` | none |
| 0x40 | writes `counter` | sets `EWIF`; interrupt if `EWI` (RM §8.2.1) |
| 0x3F | unreachable | reset |

The counter keeps falling between `feed`'s read and write. The driver masks interrupts around
the pair. The whole-image bound applies when flash programming is linked. The straight-line path between MMIO accesses is shorter than
the shortest WWDG tick (RM §8.2.1). A successful sample of 0x41 or
higher therefore leaves time to write before 0x3F. At 0x40 the counter may already be near its
next tick: the hardware can expire before it accepts the write. The caller must feed by 0x41
for a full tick of slack. With a window of 0x41 the only permitted sample is 0x40, so firmware
using that window must schedule its feed against the early-warning edge.

## RTC, backup registers and power

### API sketch

```zig
pub const Source = union(enum) {
    lse, lsi,
    hse: struct { divider: ?enum { div128, div512 } = null }, // required where the divider is not known
};
pub const Error = error{ Timeout, SourceLocked, ClockUnconfigured, OutOfRange, LotDependent,
                         Busy };
pub const Rtc = struct {
    pub fn init(comptime cfg: struct { source: Source, prescaler: ?u20 = null, hse_frequency: ?u32 = null },
                timeout) Error!Rtc;                             // claims (Busy); keeps a running RTC
    pub fn counter(self) Error!u32;                             // waits RSF if unsynced; double read
    pub fn resync(self) Error!bool;                             // clear RSF, wait for it; true if RSF low was sampled
    pub fn set_counter(self, value: u32, timeout) Error!void;   // config mode
    pub fn set_alarm(self, value: u32, timeout) Error!void;
    pub fn take_flags(self) packed struct { second, alarm, overflow: bool };
    pub fn deinit(self) void;                                   // releases the claim; the RTC keeps running
};
pub const backup = struct {
    pub const count: comptime_int;          // variant capacity: RM §4.3, Table 4-1
    pub fn read(index: u6) u16;             // index 1..count = BKP_DATAR1..DATARcount
    pub fn read_before(index: u6, deadline: ?Deadline) error{ ClockUnconfigured, Timeout }!u16;
    pub fn write(index: u6, value: u16) error{TamperLatched}!void;
    pub fn write_before(index: u6, value: u16, deadline: ?Deadline)
        error{ ClockUnconfigured, TamperLatched, Timeout }!void;
    pub fn configure_tamper(cfg: ?struct { active_high: bool }) error{ClockUnconfigured}!void;
    pub fn take_tamper() error{ClockUnconfigured}!bool; // TEF, cleared through CTE
};
pub const power = struct {
    pub fn enable_backup_access() error{ClockUnconfigured}!void;
    pub fn enable_backup_access_before(deadline: ?Deadline)
        error{ ClockUnconfigured, Timeout }!void;       // PWR_CTLR.DBP
};
```

### Rules

- Access: enable `PWREN` and `BKPEN` in `RCC_APB1PCENR`, then
  `PWR_CTLR.DBP` for writes (RM §4.2, §2.4.1 bit 8). Untimed backup data
  `read` and `write` can use the internal gate/access path before Ready and
  preserve write protection and tamper reporting. Public power setup, tamper
  configuration and acknowledgment, and the deadline-taking backup entry points
  return `ClockUnconfigured` before Ready without changing registers. A null
  deadline on a checked entry skips the time check and still requires Ready.
- `RTCSEL` cannot change once `RTCEN` is set, and clears only on a backup-domain reset (RM §3.4.9,
  §3.3.5.3). `init` on a running RTC with the same source keeps it (the counter survives system
  reset, RM §6.2.2); with a different source it returns `SourceLocked` and never issues `BDRST`
  itself, because `BDRST` also clears the backup data registers. The RM does not say whether a set
  `RTCSEL` with `RTCEN` clear, as an interrupted first init leaves it, accepts another source, so
  `init` treats any set `RTCSEL` as locked.
- `PSCR` is write-only and the RTC keeps running across system reset, so nothing shows which
  prescaler a running RTC uses. `init` commits the requested prescaler on every call, without
  clearing the counter or alarm: the divider reloads it at its next overflow (RM §6.2.1, §6.3.6).
  This covers a reset halfway through first init and firmware that changes the prescaler, the
  HSE frequency or the HSE divider. The driver reserves no backup data register. The SDK's RTC
  example calls `BKP_DeInit` unconditionally.
- The driver checks the caller deadline with interrupts masked immediately before changing
  backup access, oscillator enable, RTCSEL/RTCEN, RSF or CNF. It
  waits for the hardware with interrupts enabled. If the deadline prevents releasing CNF,
  the next timed RTC entry releases it under its own deadline and waits for RTOFF. A write begun in time can still return `Timeout` while the hardware commits it.
- HSE divider: on V20x_D6 RM §3.4.9 makes it /512 or /128 by lot, and on V20x_D6 and V20x_D8
  DS V2.7 §2.5.12 says /128 where the RM says /512 (D8) or lot-dependent (D6). On those two
  variants `init` with `.hse` and no `divider` returns `LotDependent`; a caller who passes the
  divider gets it used for the prescaler, and a wrong guess scales the RTC by the ratio of the candidate dividers. HSE
  requires a compile-time `hse_frequency` from the RTC configuration or board clock configuration,
  even when the system clock uses HSI. A missing frequency is a compile error. On D8W
  (/512) and V30x (/128) the RM's divider is used.
- `init` starts LSI or LSE and waits for the source ready flag under the caller's deadline
  (RM §3.4.9–§3.4.10, DS V2.7 Tables 4-12 and 4-14). Return `Timeout` if it never
  becomes ready. Derive the default prescaler from the nominal source rate.
- Reads wait for `RSF` after reset, wake or APB1 clock stop (RM §6.2.3, §6.3.2). A system reset
  clears `RSF` (`RTC_CTLRL` resets to 0x0020, RM §6.3 Table 6-1), and a standby wake resets the
  microcontroller (RM §2.3). After a stop-mode wake or an APB1 clock stop the hardware leaves `RSF`
  set, and RM §6.3.2 asks software to clear it first; the driver cannot see the wake. So: `init`
  clears `RSF` (`RTC_CTLRL` mask, Invariants) and waits for it; `resync` does the same and must be
  called by firmware after re-enabling the APB1 clock, before the next `counter` or `set_*`;
  `counter` waits for `RSF` if it is clear. Stop mode is not supported by the port yet
  ([CH32V startup](ch32v-startup.md)); when a low-power design admits it, the stop-wake case
  joins the APB1 case here.
- `resync` and `counter` derive the internal synchronization budget from the slowest
  supported source rate. Use the minimum LSI rate, nominal LSE with margin, and the
  board HSE rate with the largest supported divider and margin. This keeps a wrong
  caller divider from shortening the wait. For `init` and `set_*`, the caller's
  deadline covers every wait, including RSF and RTOFF (RM §6.2.3, DS V2.7 Tables 4-12
  and 4-14). These waits return `Timeout` if the clock stops.
- Writes to `PSCR`, `CNT`, `ALRM` follow RM §6.2.3: wait `RTOFF`, set `CNF`, write, clear `CNF`,
  wait `RTOFF`, all under one deadline. The SDK's `RTC_SetCounter`/`RTC_SetAlarm` skip the leading
  `RTOFF` wait. Alarm replacement begins once both ALRM halves are staged. If the
  deadline expires in CNF before either half is written, the existing alarm stays armed.
  During alarm replacement, `take_flags` acknowledges each observed ALRF
  without reporting it. After RTOFF the writer samples and discards any remaining latch
  before arming event reporting. Choose a compare value that is still ahead when the call
  returns. After a commit timeout, `take_flags` suppresses ALRF until CNF has been released
  and RTOFF is observed. It discards any latch in that sample before rearming.
- Every write to `RTC_CTLRL` uses the register's mask (Invariants): `CNF` sits beside the RW0
  flags, and a write of 1 to it enters configuration mode.
- `counter` reads high, low, high and repeats the low read if the high halves differ (the SDK's
  `RTC_GetCounter` does the same).
- On the QT Py there is no LSE crystal: the source is LSI, and accuracy is the LSI's (25 to 60 kHz,
  DS V2.7 Table 4-14). `BKP_OCTLR.CAL` only slows the clock, 0 to 121 ppm (RM §4.3.2).
- Backup data: `index` 1..`count` names `BKP_DATAR1`..; registers 1-10 sit at offsets 0x04-0x28 and
  11-42 at 0x40-0xBC (RM §4.3 Table 4-1), and the driver maps across the gap. While `TEF` is set,
  writes to the data registers are ignored (RM §4.3.4), so `write` returns `TamperLatched` then.
- Tamper: a tamper event clears all backup registers; set `CTE` before enabling `TPE`, and change
  `TPAL` only while `TPE` is 0 (RM §4.2.2, §4.3.3). `take_tamper` reads `TEF` and clears it through
  `CTE`.

### Design tables: RTC configuration mode

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `unsynced` | APB1 view stale, `RSF`=0 | system reset (and standby wake, a reset); `init` or `resync` clearing `RSF` | `RSF` set by hardware on an RTCCLK edge | hardware |
| `stale` | APB1 view may be stale, `RSF` still 1 | APB1 clock stop (the hardware does not clear `RSF`, RM §6.3.2) | `resync` (→ `unsynced`) | foreground (must call `resync`) |
| `ready` | counting, RTOFF=1 | sync, end of a write | `set_*`, APB1 clock stop | foreground |
| `config` | counting, CNF=1, shadow writes | `CNF=1` | `CNF=0` | foreground |
| `committing` | copying to backup domain, RTOFF=0 | `CNF=0` | `RTOFF=1` | hardware |

| Event | `ready` | `config` | `committing` | Cleared |
| --- | --- | --- | --- | --- |
| SECF/OWF | latched, reported by `take_flags` | latched | latched | by `take_flags`, `RTC_CTLRL` mask |
| ALRF | reported by `take_flags` once armed | reported until the replacement is staged | latched, suppressed during replacement | once per sampled latch by `take_flags`, or by `set_alarm` after RTOFF before rearming |
| RSF | set by hardware after sync | n/a | n/a | by `init` and `resync` before they wait for sync; not by hardware after a stop wake |
| RTOFF rises | n/a | n/a | → `ready` | hardware |
| TEF (backup) | data registers cleared, writes ignored | same | same | by `take_tamper` (`CTE`); before enabling `TPE` |

| Call | `unsynced` | `stale` | `ready` | `config` | `committing` |
| --- | --- | --- | --- | --- | --- |
| `init` | `Busy` if claimed, else run | same | same | unreachable (synchronous) | same |
| `counter` | waits for RSF (internal deadline), `Timeout` | runs on a possibly stale view: the caller's duty to `resync` first | run | run (old value) | run (old value) |
| `resync` | waits for RSF | clears RSF, waits | clears RSF, waits | unreachable | clears RSF, waits |
| `set_counter`, `set_alarm` | waits for RSF | as `counter`: `resync` first | run | unreachable (synchronous) | waits for RTOFF first |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| prescaler | 20 bits | RM §6.1, §6.3.3 | `init` |
| counter | 32 bits | RM §6.1 | `counter` |
| LSI | 25/39/60 kHz (V203x6/x8), 25/32/45 kHz (V203RB) | DS V2.7 Table 4-14 | default prescaler, deadlines |
| LSI start-up | Typical source startup | DS V2.7 Table 4-14 | caller's `init` deadline |
| LSE start-up | Typical source startup | DS V2.7 Table 4-12 | caller's `init` deadline |
| write completion, RSF | Synchronization budget at slowest supported source | RM §6.2.3 and RTC source rules above | `RSF` deadline. `RTOFF` uses caller deadline |
| HSE | 3-25 MHz | DS V2.7 features list | HSE `RSF` deadline |

## CAN

### API sketch

```zig
pub const Identifier = union(enum) { standard: u11, extended: u29 };
pub const Frame = struct { id: Identifier, remote: bool = false, dlc: u4, data: [8]u8 };
pub const Timing = struct {
    brp: u10, ts1: u4, ts2: u3, sjw: u2,                  // register values (actual = value + 1)
    pub fn init(comptime pclk1_hz: u32, comptime bitrate: u32,
                comptime sample_point_permille: u16) Timing; // compile error if not exact
};
pub const Filter = struct {
    kind: union(enum) { mask32: struct { id: u32, mask: u32 }, list32: [2]u32,
                        mask16: [2]struct { id: u16, mask: u16 }, list16: [4]u16 },
    fifo: enum { fifo0, fifo1 },
};
pub const Config = struct {
    timing: Timing,
    mode: enum { normal, silent, loopback, silent_loopback } = .normal,
    auto_bus_off_recovery: bool = false,  // ABOM
    auto_retransmit: bool = true,         // !NART
    tx_order: enum { identifier, request } = .identifier, // TXFP
    rx_overflow: enum { discard_new, overwrite_last } = .discard_new, // RFLM=1 / 0
    wake_on_bus: bool = false,            // AWUM
    run_in_debug: bool = false,           // DBF=0; reset value DBF=1 stops CAN in debug
};
pub const Error = error{ Timeout, Busy, BusOff, NoMailbox, RxOverrun,
                         InvalidFilter, InvalidDlc, InvalidTiming, InvalidRing, ClockUnavailable, NotStarted, Faulted };
pub const ErrorState = enum { active, warning, passive, bus_off };

pub fn Instance(comptime controller: enum { can1, can2 }) type {
    fn init(self: *@This(), config: Config, filters: []const Filter,
            rx_ring: []Frame) Error!void;                    // claims: Busy
    fn transmit(self, frame: Frame) Error!TxTicket;          // claims a free mailbox
    fn poll_transmit(self, ticket: TxTicket) error{Faulted}!?TxResult;      // ok, arbitration_lost, error, aborted
    fn abort(self, ticket: TxTicket) error{Faulted}!void;
    fn receive(self) Error!?Frame;                           // ring; RxOverrun once, then frames
    fn error_state(self) error{Faulted}!ErrorState;
    fn error_counters(self) error{Faulted}!ErrorCounters; // consumes the first sampled LEC
    fn recover(self, deadline) Error!void;                    // INRQ cycle after bus-off, ABOM=0
    fn sleep(self, deadline) Error!void; fn wake(self, deadline) Error!void;
    fn deinit(self, deadline) Error!void;                    // releases the claim and clock gates
};
```

`init` waits for `INAK`/`SLAK` under an internal deadline from the Timing budget and has `Timeout`
in its error set. `recover`, `sleep`, `wake` and `deinit` take a finite absolute
`time.Deadline` formed on HAL time. CAN reports `ClockUnavailable` if the selected
time cannot serve the wait or PCLK1 cannot be decoded. Check time availability first.
Check the deadline before and after polling completion flags, which carry no event
timestamp. Prepare the control value and flag mask before the final check. With
interrupts masked for the check and write, sample the selected counter, including
a pending TIM2 wrap if applicable, and leave margin for the register write. Bound
that interval for the selected backend in both Debug and Release builds. Call from
one foreground context and keep the initialized handle and receive storage stationary.
The receive ring must have at least one slot.
A manually constructed `Timing` is checked against the bit segment rules and the live PCLK1.
`poll_transmit` consumes a completed ticket and releases its mailbox. Completed tickets and
buffered frames can still be retrieved after normal `deinit`. To drain retained frames, keep
the original receive storage valid and unchanged until the frames are consumed or a later
`init` replaces it. If the storage is released or reused earlier, abandon detached
`receive` calls until a later successful `init`. A failed
mode handshake retains the handle and claim in `faulted`, including when `init` made the request.
Call `deinit` on that handle to reset the controller and release the claim. Every `deinit`
path and every failed `init` that releases the claim also clears `CAN2EN` for CAN2 and
`CAN1EN` once neither controller is attached; CAN2 needs `CAN1EN` for the shared filter block.

The names follow `port/espressif/esp/src/hal/twai.zig` (`Frame`, `Identifier`, `Timing`,
`Filter`). There is no `drivers/src/base` CAN interface yet; one follows when a second port needs
it.

### Rules

- CAN leaves reset in sleep mode (RM §24.2.1). `init`: clear `SLEEP`, set `INRQ`, wait `INAK=1`
  and `SLAK=0`; write `BTIMR` (including `SILM`/`LBKM`, init mode only, RM §24.3, §24.7); clear
  every latched flag (`TSTATR` per mailbox, `RFIFOx` `FULL`/`FOVR`, `STATR` `ERRI`/`WKUI`/`SLAKI`,
  `ERRSR` `LEC` = 111b) before enabling interrupts; set filters; clear `INRQ`, wait `INAK=0`. Every
  wait has a deadline (Timing budget). The SDK uses a fixed iteration limit, and
  `CAN_Sleep` checks `SLAK` without waiting.
- `CAN_CTLR.DBF` (b16) resets to 1: during a debug halt the transceiver is disabled while the FIFOs
  stay readable (RM §24.7.1). `init` keeps it unless `run_in_debug` is set; `CAN1_STOP`/`CAN2_STOP`
  in `DBGMCU_CR` (RM §34.2.1) are separate.
- Registers are accessed as 32-bit words (RM §24.7).
- Bit timing: Tq = (BRP+1) × tPCLK1, bit = (TS1+1) + (TS2+1) + 1 Tq, rate ≤ 1 Mbit/s
  (RM §24.7.8, §24.1). RM §24.5.8 omits the +1 on BRP in its prose; the register section is followed.
- Filters: 14 banks per controller. Each bank takes 8 B. RM §21.2.2 reserves 128 B for CAN1
  alone and 256 B for both CAN controllers, so the driver limits CAN1 to banks 0–13 on all
  variants. On V30x D8C, `CAN2SB` stays at 14 and banks 14–27 belong to CAN2. Bank registers change
  only with `FCTLR.FINIT=1`, which pauses filtering for both controllers sharing the block
  (RM §24.2.1, §24.7.19). When both are enabled, each preserves the other's banks. Empty filters
  install one accept-all mask bank to FIFO0.
- Filter table placement and the SDK copy: the filter table uses the high 128 B of the 512 B SRAM
  shared with USBD, or the high 256 B when CAN1 and CAN2 are both used (RM §21.2.2). After writing a
  bank, the SDK's `CAN_FilterInit` copies 64 half-words from `0x40006000 + 768` to
  `0x40006000 + 512` on V20x_D6 when the undocumented `0x40022030[27:24]` reads 0, and on V20x_D8
  when a probe write to `0x400250A0` (with `RCC_AHBPCENR` bit 17 set) does not read back. The driver
  mirrors both conditions and the copy, with a comment citing the SDK. In USBD packet-memory
  offsets that copy writes bytes 256-383, which the RM assigns to USB (see Coexistence with USB).
- Transmit: three mailboxes; write ID/DLC/data, then `TXRQ` (RM §24.5.1). Completion per mailbox
  is `RQCPx` with `TXOKx`, `ALSTx`, `TERRx` in `TSTATR`. Each of the four is RW1Z on its own
  (RM §24.7.3); the ISR clears all four of one mailbox with the `TSTATR` mask (Invariants), which
  writes 0 to every `ABRQ`, before that mailbox's slot is released for the next `TXRQ`. `abort`
  sets `ABRQx`. The latched hardware result takes precedence if transmission completed before
  the request could abort it (RM §24.5.3, §24.7.3).
- Receive: two FIFOs of three; read `RXMIR`/`RXMDTR`/`RXMDLR`/`RXMDHR`, then `RFOM` releases the
  slot (RM §24.5.5). `FULLx` and `FOVRx` are RW1Z beside `RFOMx` (RM §24.7.4); they are cleared with
  the `RFIFOx` mask so the clear never releases a frame. `RFLM=1` (`discard_new`) drops the new frame
  on overflow, `RFLM=0` (`overwrite_last`) overwrites the last stored one (RM §24.7.1).
- Errors: active below 128, passive above 127, bus-off above 255 TEC (RM §24.5.7). Recovery needs the specified sequence of consecutive recessive bits
  (RM §24.5.7, §24.7.1 `ABOM`), automatically
  with `ABOM=1`, else by an `INRQ` cycle. On a loaded bus each occurrence is one frame's end of
  frame and intermission. Budget a loaded bus using the required recovery sequence
  and longest frame at the configured bit rate.
- `recover` (ABOM=0, `bus_off`): aborts every queued mailbox (`ABRQx`) and waits for its `RQCPx`,
  so each ticket records the latched transmit or abort result (RM §24.5.3, §24.7.3). With this
  controller's vectors masked it sets `INRQ`, waits for `INAK=1`, reconciles, clears `INRQ` and
  waits for `INAK=0`. It then unmasks the vectors and waits for `BOFF=0`. An INAK timeout enters
  `faulted`. A timeout waiting for BOFF alone leaves the controller in `bus_off`. A subsequent
  call waits again if BOFF is still set and succeeds without waiting if it already cleared.
- Before taking a buffered frame, `receive` samples and acknowledges pending `FOVR` in both
  FIFOs with interrupts masked. It returns `RxOverrun` once for those flags and any losses
  already counted by the ISR or reconciliation. Subsequent calls can return retained frames,
  or `null` when the ring is empty. Detached reads use the recorded count only.
- `LEC` is `ERRSR[6:4]`, RW (RM §24.7.7). During live service the driver samples around the ERRI
  acknowledgement and leaves ERRSR untouched. It keeps the first sampled valid LEC until
  `error_counters` reports and consumes it, discarding later samples while that slot is occupied.
  A changed, valid post-acknowledgement sample is kept even if ERRI reasserts. The driver
  remembers that sample to avoid reporting it again when acknowledging the pending interrupt.
  An unchanged snapshot after the clear was not sampled again. A reasserted ERRI in that case
  can report a repeated error, including an ACK error with unchanged counters. Hardware has
  one LEC field and no event sequence, so errors between samples can coalesce.
- Debug freeze: `CAN1_STOP` b20, `CAN2_STOP` b21 (RM §34.2.1).
- Pins: CAN1 on PA11/PA12, PB8/PB9 or PD0/PD1 (`CAN1_RM`, RM §10.2.11 Table 10-35); CAN2 on
  PB12/PB13 or PB5/PB6 (Table 10-36). Silent loopback needs no pins: the driver leaves the GPIO
  alone in that mode, so on the QT Py (PA11/PA12 are USB, PB8 is the BOOT0 button) the self-test
  does not touch them. In physical bus modes the application selects and configures its pins and
  AFIO remap before calling `init`.
- Time-triggered mode (`TTCTLR`/`TTCNT`) is out of scope; those registers are missing from the SVDs.

### Coexistence with USB (V20x and V30x)

- **Packet memory.** With CAN in use, USBD owns the low 384 B of the shared 512 B SRAM and the CAN
  filters the high 128 B; with CAN1 and CAN2 both in use, USBD owns the low 256 B and the filters
  the high 256 B (RM §21.2.2). The USBD limit is a comptime value
  (`can_resources.zig:pma_limit`): 384 B when the firmware uses CAN1 only, 256 B when it uses CAN2, and 256 B on variants that may need the SDK
  copy. CAN firmware declares `pub const ch32v_can: microzig.hal.can.Use = .can1` (CAN1 only) or
  `.can2` (permits both controllers) in its root. The same value limits PMA and controls which CAN
  instances can initialize. The target identifies the silicon variant at comptime. With no
  declaration the full 512 B is available to USB.
- **BTABLE sizing.** A buffer description table for all eight endpoints takes 64 B. With CDC that
  would total 272 B (BTABLE 64, EP0 64, CDC notification 16, bulk OUT 64, bulk IN 64), over the 256 B
  limit of the QT Py (V20x_D6, SDK copy). `usbd.PolledConfigured` sizes the BTABLE to 8 B × (highest endpoint number in use + 1), since an endpoint's entry
  sits at offset 8 × its number (`usbd.zig:Btable`). CDC's endpoint numbers come from
  `core/src/core/usb.zig:next_ep`: EP0 and 1..3 with `unique_endpoints` (BTABLE 32 B, CDC total
  240 B). CDC requires this option with `PolledConfigured` because disabling it pairs interrupt
  IN and bulk OUT on EP1. Each EPR has one EP_TYPE (RM §21.3.6), so a shared endpoint number is valid
  only when both directions use the same transfer type. `usbd.PolledConfigured` takes a
  `usb.Configuration` and constructs the controller and PMA layout together. It checks the
  table and all aligned endpoint buffers against the PMA limit at comptime. Its `poll` accepts
  only the resulting `Device.Controller` type. The legacy USB-only `Polled` API keeps the
  configured endpoint capacity (`max_endpoints_count`, which also sizes its BTABLE), runtime allocation bound, and the EPR type selected on the
  first open. Use `PolledConfigured` for compile-time checks of the shared EPR type.
- **Shared vectors.** IRQ 35 is USB_HP or CAN1_TX, IRQ 36 USB_LP or CAN1_RX0 (RM §9.3 Table 9-2;
  `qingkev4-rv32imac.zig: USB_HP_CAN1_TX`, `USB_LP_CAN1_RX0`). On V20x and V30x, `irq_share.zig`
  supplies both as `hal.default_interrupts` entries in an image that uses USBD or CAN1, and only
  there. USB firmware declares `pub const ch32v_usbd` as `true` in its root, as CAN firmware
  declares `ch32v_can`. As `can.zig` checks `ch32v_can` in a `comptime` block in `Instance.init`,
  `usbd.zig` checks `ch32v_usbd` in one in `try_init`, which `init` calls, so starting USBD
  without it is a compile error outside a test build. The type functions carry no check because
  the port's host tests instantiate them under a test runner root, and the check exempts
  `builtin.is_test` because those tests call `init`. The example roots that declare it, and how
  a source shared with V30x boards declares it only for USBD images, are listed in
  [usb-device.md](usb-device.md#merged-stage-gate-installation). An
  image with neither keeps today's rule: no HAL default on 35 and 36, and an application handler
  there needs no `overwrite_hal_interrupts`. An image with CAN1 and no USBD keeps the dispatcher it
  has today, and an application handler on 35 or 36 still needs `overwrite_hal_interrupts`; for it
  the change is CAN1's side of the rules below (line enable through `irq_share`, source masking,
  no pending clears on 35 and 36), and `dispatch` finds the USBD slot empty. The
  rules are those of the USBD EP0 gate
  ([usb-device.md, merged-stage gate installation](usb-device.md#merged-stage-gate-installation)):
  `irq_share` holds a service slot for USBD and one for CAN1, owns the PFIC enable of lines 35
  and 36 (`attach` enables the lines a slot uses, `detach` disables a line no attached slot uses),
  and `dispatch` calls the USBD service, then CAN1's unless its slot is masked, then the
  application hook `usbd_interrupt_hook`. An application handler on vector 36 in an image that
  declares `ch32v_usbd` true is a compile error, with `overwrite_hal_interrupts` (`cpus/main.zig:
  generate_vector_table`) set or not, unless the HAL option `usbd_vector_from_application`
  states that the handler calls `irq_share.dispatch()`.
  `CAN1_RX1` (37) and `CAN1_SCE` (38) are CAN-only. `can.zig` supplies them when CAN1 is enabled
  and supplies `CAN2_TX`, `CAN2_RX0`, `CAN2_RX1` and `CAN2_SCE` (79–82, `qingkev4-rv32imacf.zig`)
  when CAN2 is enabled on V30x D8C. These handlers call the per-controller service pointer.
  Masking a controller's vectors during the reconcile uses the PFIC for every vector but 35 and
  36. For those two, CAN1 masks its own source instead: it saves and zeroes CAN1 INTENR and sets
  its slot masked, and unmasking restores both; each transition runs whole inside the global
  critical section, so vector 36 never sees it half done. While masked, CAN1's INTENR writes
  (init's whole-register write, the reconcile's `FMPIEx` clear on a full ring) go to the saved
  copy only (one accessor; a read-modify-write reads the saved copy), so they take effect at the
  unmask and the restore does not undo them. CAN1 never disables lines 35 and 36 and never
  clears their PFIC pending bits, so USBD's gate service keeps running through CAN1's init,
  `recover`, `sleep`, `wake`, `deinit` and a fault; CAN1 clears its own status flags instead.
  CAN1's service and its foreground critical sections delay vector 36, and so count toward the
  USBD gate latency.
- **USBD interrupt masks.** In every image that uses USBD, with CAN1 or without it, USBD enables
  `CNTR.CTRM` alone, while no EP0 latch is held, and the gate service clears it at an EP0 latch
  until the release. `CNTR.RESETM` stays clear and the poll reads ISTR RESET. An application that schedules foreground polling from the
  USB interrupt does so through `usbd_interrupt_hook`.

### Design tables: CAN

Phases:

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `sleep` | clock stopped (reset state) | reset, `sleep` | `init`, `wake`, bus wake-up (`AWUM`) | foreground; hardware with `AWUM` |
| `init` | off the bus, INAK=1 | `init`, `recover`, `deinit` | `INRQ=0` and INAK=0 | foreground |
| `active` | on the bus, error active or warning | leaving `init` | counters > 127, bus-off, `sleep`, `deinit` | hardware (error state), foreground (calls) |
| `passive` | on the bus, passive error flags only | counters > 127 | counters < 128, bus-off | hardware; ISR records it |
| `bus_off` | off the bus | TEC > 255 | 128 occurrences of 11 recessive bits with ABOM=1 (hardware), or `recover` then the same count | hardware, or foreground via `recover` |
| `faulted` | unknown, controller vectors masked (CAN1 on 35/36: its INTENR zeroed and its `irq_share` slot left empty) | failed mode handshake or failed teardown sequence | `deinit` pulses the controller's APB1 reset and releases the claim and clock gates | foreground |

Ownership:

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `tx_slot[0..2]` state (free, queued, done + result) | foreground (claim, release, abort, reconcile), ISR (done) | both | foreground critical section or masked controller vectors; ISR writes only `queued → done` |
| `tx_slot[i].ticket` sequence | foreground | foreground | single writer; controller-wide sequence distinguishes tickets even across claims |
| `rx_ring` head | ISR, reconcile | producer | the common ISR service masks nested interrupts; foreground reconciliation masks the controller's vectors |
| `rx_ring` tail | foreground | foreground | single consumer. Optional detached reads retain the caller's storage until drained or abandoned. |
| `rx_ring` count | ISR, reconcile, `receive` | both | consumer critical section; producer has exclusive access until it returns |
| `rx_overrun` count | ISR, reconcile, foreground `receive` | foreground | `receive` samples and clears both FIFO flags and consumes the count in one critical section |
| `CAN_INTENR.FMPIEx` | ISR and reconcile (`drain_fifo` clears it when the ring is full), foreground (`receive` sets it after freeing a slot; `init` writes the whole register before the vectors are enabled) | hardware | the ISR and `receive` write it in the critical section the ring uses, the reconcile and `init` under masked controller vectors; on CAN1 every write goes through its INTENR accessor, so while the 35/36 slot is masked it lands in the saved copy and takes effect at the unmask |
| CAN1 saved INTENR copy, 35/36 slot-masked flag | foreground (`mask_vectors`, `unmask_vectors`, the INTENR accessor), ISR (the accessor, through `drain_fifo`) | `dispatch`, the accessor, `unmask_vectors` | global critical section: each transition and each accessor write is one step under it |
| `claimed` | `init` (set), `deinit` (clear) | `init` | critical section |
| `error_state`, first sampled LEC | ISR, reconcile and foreground `error_counters` | foreground | critical section or masked controller vectors. Preserve the first valid code until `error_counters` consumes it. Later samples are discarded while it is pending. |
| requested `Config` | foreground | foreground | never reused for current hardware state |
| faulted state, completed manual INRQ cycle | foreground | foreground | one foreground caller. Only the BOFF observation is retryable. |

Events × phases:

| Event (enable) | `sleep` | `init` | `active` | `passive` | `bus_off` | `faulted` | Cleared |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `RQCPx` (TMEIE) | impossible | possible: completed or aborted before INAK=1; reported by the reconcile | record TXOK/ALST/TERR into the slot, mark done | same | aborted by `recover` | No service | `TSTATR` mask for mailbox x (all four flags), in the ISR or reconcile after recording; before the slot is reused. Submission does not repeat the clear. |
| `FMPx > 0` (FMPIEx) | impossible | possible: received before INAK=1; drained by the reconcile | drain FIFO into ring, `RFOM` each | same | impossible | No service | `RFOM` per frame |
| `FULLx` (FFIEx) | impossible | possible: latched before INAK=1; reconcile | drain (same handler) | same | impossible | No service | `RFIFOx` mask after draining |
| `FOVRx` (FOVIEx) | impossible | possible: latched before INAK=1; reconcile | count overrun, drain | same | impossible | No service | `RFIFOx` FOVR mask immediately after counting, before draining or returning a retained frame |
| ring full when a frame arrives | n/a | n/a | leave the frame in the FIFO, mask FMPIE until `receive` frees space | same | n/a | No service | `receive` re-enables FMPIE |
| `EWGF`/`EPVF`/`BOFF` (EWGIE/EPVIE/BOFIE + ERRIE) | impossible | impossible | update `error_state` | same | update; with ABOM=0 stay until `recover` | No service | `ERRI` with the `STATR` mask between LEC samples; state bits are status |
| `LEC` 1..6 (LECIE) | impossible | impossible | latch first sample | same | same | No service | ERRI acknowledged once after the first sample. Remember a post-clear sample from reasserted ERRI to avoid replay. No live write to ERRSR. |
| `WKUI` (WKUIE) | bus activity | impossible | impossible | impossible | impossible | No service | `STATR` mask; cleared by `sleep` before it sets `SLEEP` |
| `SLAKI` (SLKIE) | entered sleep | impossible | impossible | impossible | impossible | No service | `STATR` mask; cleared by `sleep` before it sets `SLEEP` |
| frame or transmission completed between the `INRQ` request and INAK=1 | n/a | reconcile: with this controller's vectors masked, after INAK=1 (no further bus activity), the ISR body runs once, so every done mailbox and stored frame is reported | n/a | n/a | n/a | No service | by the reconcile |
| Mode acknowledgement misses its deadline | `wake` or `init` → `faulted` | init entry/exit or teardown → `faulted` | `sleep` or teardown → `faulted` | same | recover INAK or sleep/teardown → `faulted`; BOFF wait alone is retryable | Only RCC reset | RCC APB1 reset |

`INRQ` takes effect after current activity completes (RM §24.7.1). Reconcile after `INAK=1`
with vectors masked, including late TX results and FIFO frames. If the ring cannot hold all
latched frames on normal teardown, `receive` reports the excess through `RxOverrun`.
A timeout before the first sleep, wake or manual recovery mode request leaves the mode
unchanged. A sleep timeout also aborts any queued mailboxes. An acknowledgement timeout or
loss of the timeout clock after issuing a request enters `faulted`. An expired deadline during
a mode change that has already started, or during teardown, also enters `faulted`. In `faulted`, only `deinit`
can act. It pulses `CAN1RST` or `CAN2RST` (RM §3.4.5), retires tickets and frames and releases the
claim without waiting on the controller. On a dual-CAN part a CAN1 reset preserves the active
CAN2 filter configuration across the shared filter block reset.

`SLAKI` or `WKUI`, cleared before the request, can prove sleep entry if automatic wake-up
has already cleared `SLAK`. Mode requests are never retried or superseded after a timeout.
The ISR visits each mailbox and drains each FIFO up to its hardware depth with nesting
masked (RM §24.5.5). [QingKe V4 Microprocessor Manual, §8.3](https://ch32-riscv-ug.github.io/WCH-common/datasheet_en/QingKeV4_Processor_Manual.PDF#page=42)

Entry points × phases:

| Call | `sleep` | `init` | `active` | `passive` | `bus_off` | `faulted` |
| --- | --- | --- | --- | --- | --- | --- |
| `init` | run, or `Busy` if claimed | `Busy` | `Busy` | `Busy` | `Busy` | `Faulted` |
| `transmit` | `NotStarted` | `NotStarted` | run, or `NoMailbox` | run (hardware may delay) | `BusOff` | `Faulted` |
| `poll_transmit`, `abort` | run (slots aborted) | run | run | run | run | `Faulted` |
| `receive` | run (ring only) | run (ring only) | run | run | run (ring only) | `Faulted` |
| `error_state`, `error_counters` | run | run | run | run | run | `Faulted` |
| `recover` | `NotStarted` | run (no-op) | run (no-op) | run (no-op) | with ABOM=0, abort mailboxes, INRQ cycle, reconcile, wait INAK=0 then BOFF=0; with ABOM=1 or after the manual cycle, wait only for BOFF=0; `Timeout` while BOFF stays set | `Faulted` |
| `sleep` | run (no-op) | run | run: waits for queued mailboxes or aborts them on deadline | same | run | `Faulted` |
| `wake` | run | run (no-op) | run (no-op) | run (no-op) | run (no-op) | `Faulted` |
| `deinit` | run | run | run (abort mailboxes, INRQ, reconcile, sleep) | same | same | Reset using RCC and release claim and clock gates |

Timing budget:

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| bit rate | ≤ 1 Mbit/s | RM §24.1 | `Timing.init` |
| TS1, TS2, SJW, BRP ranges | 1-16, 1-8, 1-4 Tq; 1-1024 | RM §24.7.8 | `Timing.init` |
| transmit mailbox capacity | Three mailboxes | RM §24.5.1 | Transmit admission |
| receive FIFO depth | Three frames per FIFO | RM §24.5.5 | ISR drain deadline |
| shortest frame | Standard ID, empty payload and intermission | CAN 2.0 Part A, Data Frame and Interframe Space | ISR budget from available FIFO capacity and configured bit rate |
| longest frame | Extended ID, maximum payload and worst-case stuffing | CAN 2.0 Part B, Data Frame and Bit Stuffing | INAK/SLAK budgets at configured bit rate with margin |
| bus-off recovery | Required recessive sequences on an idle bus. Use longest frame and intermission for a loaded bus | RM §24.5.7, §24.7.1 `ABOM` | minimum useful `recover` deadline |
| INAK/SLAK response | no figure in the RM | open | deadlines above |

Spec rules (host tests are pure functions over `Timing`, `Filter`, and frame packing):

| Clause | Rule | Host test |
| --- | --- | --- |
| CAN 2.0 Part A/B, Data Frame | Standard ID 11 bits, extended 29 bits; the `Identifier` union makes other widths unrepresentable | `can: identifier pack round trip` |
| ISO 11898-1:2015, DLC coding | Transmit DLC 0-8; DLC 9-15 on receive means 8 data bytes, `dlc` keeps the raw value | `can: dlc above 8 reads 8 bytes` |
| CAN 2.0 Part A, Remote Frame | A remote frame carries no data; its DLC is the requested length | `can: remote frame packs no data` |
| CAN 2.0 Part B, Bit Timing Requirements | 8 to 25 Tq per bit; SJW ≤ min(4, phase segment 1); phase segment 2 ≥ information processing time (2 Tq). TS1 holds propagation and phase segment 1, so TS1 must leave at least one Tq for propagation (SJW < TS1), and the driver also keeps SJW ≤ TS2 | `can: timing rejects out-of-range segments` |
| CAN 2.0 Part B, Bit Timing Requirements | `Timing.init` hits the requested rate exactly and the sample point within one Tq, else compile error | `can: timing exact for 125k..1M at 36/72 MHz PCLK1` |
| CAN 2.0 Part B, Fault Confinement | passive at TEC or REC > 127, bus-off at TEC > 255 (matches RM §24.5.7) | `can: error state from counters` |
| RM §24.5.6 | 16-bit filters carry STID, RTR, IDE, EXID[17:15]; 32-bit carry STID, EXID, IDE, RTR | `can: filter bit layout` |
| RM §24.5.2 | With `TXFP=0` the lower ID wins, then the lower mailbox | `can: mailbox priority model` |
| RM §24.7.6–7 | Report the first sampled valid LEC before accepting another sample into the software latch. An already sampled ERRSR snapshot is consumed only once. | `can: first sampled LEC stays latched until reported`, `can: preserve the first post-clear LEC without replaying its pending interrupt`, `can: reasserted ACK errors with unchanged counters report again` |
| RM §24.5.3, §24.7.3 | When abort races completion, report the latched hardware outcome | `can: abort request cannot override a latched transmit outcome` |
| RM §24.7.3, §24.7.4 | The `TSTATR` clear mask for mailbox x sets its four flags and no `ABRQ`; the `RFIFOx` clear mask never sets `RFOM` | `can: flag clear masks` |

## QT Py CH32V203 bench plan

The Adafruit QT Py CH32V203 uses the CH32V203G6U6 with 32 KiB zero-wait flash and 10 KiB SRAM
([CH32V203 DS V3.0, Table 2-1](https://ch32-riscv-ug.github.io/CH32V20x/datasheet_en/CH32V203DS0.PDF)).
The board runs from HSI at 48 MHz and has no HSE or LSE crystal. USBD uses PA11 (D−) and PA12 (D+).
The board pin names map to A0 PB1, A1 PB0, A2 PA1, A3 PA0, TX PA2, RX PA3, SCK PA5, MISO PA6,
MOSI PA7, SDA PB7, SCL PB6, NeoPixel PA4 and BOOT0 PB8.
[Adafruit pinout and schematic](https://learn.adafruit.com/adafruit-qt-py-ch32v203/pinouts)

Build `qtpy_ch32v203_usb_cdc` as the first bench firmware to verify USB CDC enumeration and data
transfer. Every self-test reports over USB CDC and needs no wiring. Send a byte from the
terminal to run a self-test. Set `-Dadc-ambient-c` to the measured room temperature and
`-Dadc-vdda-mv` to the measured analog supply if it differs from the board's nominal 3300 mV.
All self-tests use the board product string and `board.selftest_serial_string`.
The default ambient is 25 °C, matching the datasheet's V25 characterization point.

| Self-test | What it checks |
| --- | --- |
| `selftest_adc` | Select `timebase = .systick` and sample with `hal.time.get_ticks()`. Check Vrefint and ambient temperature against DS V2.7 Tables 4-5 and 4-30 with and without SDK offset, compare single and DMA reads, and exercise continuous-ring overrun. Follow the bench settle sweep for its intervals and reference sample set. Report the earliest stable reading and an upper bound from the TSVREFE write to the SWSTART write |
| `selftest_timer` | TIM1 PWM (MOE set, no pin) as master with `TRGO = oc1ref`; TIM3 routes ITR0 (TIM1) to TRC while counting freely (RM V2.5 §15.3.1 and §15.4.3). Measure periods by subtracting consecutive capture timestamps modulo the counter, both polled and by DMA, avoiding capture/reset ordering on the same edge. On the Adafruit QT Py CH32V203, arming while TRC was high latched an opening timestamp and treating it as a measurement produced a short apparent period. Check that the first stored timestamp remains a phase reference and verify intervals through the returned measurements. Duty is outside this check; burst DMA rewrites TIM1 `ATRLR`, `RPTCR` and `CH1CVR` (write the intervening `RPTCR` with its current value) and the captured period follows; after an active-transfer timeout, verify the partial DMA prefix and unchanged bytes after it. Verify immediate retry after success and each active error. Check that busy and expired-before-arm calls preserve the timer and staging. Forced I2C DMA contention returns `DmaBusy` before START in both directions |
| `selftest_flash` | Select `timebase = .systick` and read HAL time. Last page and last block in range: erase reads `erased_word`, program a page, read back, erase again, check `erased_word`; `WriteProtected` and `OutOfRange` paths; the image's own pages refused; `erase_page` and `erase_block` timed against HAL time (the figures for the block-erase assumption); the ISR fetch stall: TIM3 and TIM4 update interrupts at a known rate, the TIM3 handler in R0WAIT and the TIM4 handler in a linker section placed beyond R0WAIT, each counting during page erase and block erase, measured against HAL time |
| `selftest_wdg` | IWDG timeout and WWDG late and early feeds each reset the board; the next boot reports `iwdg`/`wwdg` in `reset_cause`; `TooEarly` and `OutOfRange` returned without a reset |
| `selftest_rtc` | Select `timebase = .systick`. RTC on LSI counts against HAL time within the LSI bounds (DS V2.7 Table 4-14); alarm flag; counter and backup registers survive a software reset, and after it `init` restores the default rate on an RTC that ran on a faster prescaler; `resync` clears `RSF` and sees it set again within its deadline; `SourceLocked` on a different source; `LotDependent` for `.hse` without a divider; `Busy` on a second `init` |
| `selftest_can` | Start over CDC. Follow the bench protocol for loopback rates and payload cases. Exercise filter rejection, FIFO overrun ordering, sleep, wake, recovery and expired teardown while CDC stays active |

The `selftest_adc` image is linked for 64 KiB of flash. The linker script places all code before
the read-only data, so what lies past R0WAIT is the tail of that data and the `.data` load image.
The image does not link the flash driver, so the R0WAIT bound is not asserted for it: code that
grows past R0WAIT still links, and runs with wait states.

For the flash, watchdog and RTC self-test images, send a byte after opening the CDC
port to start the test or retrieve the result after a reset. Measure the flash stall using the
ReleaseSmall image. It alone opts out of the image-wide R0WAIT bound. The flash test
uses the last erase block as destructive scratch space. Its TIM3 and TIM4 trials run separately so a stall in one handler
cannot suppress the other's samples. DMA samples FLASH_STATR on each TIM3 or TIM4 update
(RM Table 11-5) independently of the CPU. A trial needs a DMA sample with BSY set. The near
trial also needs an ISR sample with BSY set. The far trial needs to service the interrupt
at least once. An IRQ after erase can extend the gap measurement
but cannot establish the busy stimulus. Both page trials erase a programmed page. Every page
in the block is programmed again before each block trial. After each timed block
erase the bench independently reads every word and checks it against `erased_word`. For the hardware `WriteProtected` trial, provision a spare WPR sector according to the bench protocol, keeping the runnable image,
probe and destructive scratch space available. The firmware reports SKIP if it finds no
eligible protected sector. The host test also checks the
preflight protection arithmetic, including the high-sector group. The watchdog bench invalidates
its early-feed evidence if the chip survives the early-write window from the bench protocol.
It samples until reset or the protocol observation limit, so a later watchdog expiry
reports its elapsed time and fails the early-reset check. The retained millisecond sample must also match the requested IWDG range from the LSI bounds, the WWDG
late-expiry range from PCLK1 and prescaler, or the early-write limit. The ranges allow for
millisecond sampling and the final retained write. The bench snapshots reset cause before
USB initialization. The console checks at compile time that each complete line,
including CRLF, fits in one CDC packet. It retains each reset report and checkpoints
delivery when the CDC endpoint queues the line. A later timeout waiting for USB acknowledgment leaves that line
checkpointed. The RTC bench also keeps its sampled retention counter across
retries. The watchdog bench publishes the trial marker before any arm or probe that
can reset the chip and retains each negative-feed result before attempting the next.
Armed aborts and missing resets publish a distinct retained failure before requesting
system reset without waiting for USB. On reboot the failure report includes the last
elapsed sample and the reset cause. The bench enables the APB1
WWDG clock before checking WDGA after reset. RTC and IWDG oscillator startup write
RMVF as zero. USB pull-up and HSI prescaler changes preserve the lock-up latch. Only
`clear_reset_cause` acknowledges those reset-cause latches. Reads and clears both hold
the interrupt mask across RCC and EXTEND so an ISR cannot split the snapshot.

The watchdog bench requires the default software IWDG option (`IWDGSW=1`).
RM V2.5 §3.2.2 and §7.2.1 specify that NRST, software reset and watchdog expiry are
system resets and that a software-enabled IWDG is off after a system reset. An ISP jump
alone need not reset it. Wait for the reboot at the end of the watchdog trial. The bench
requests a software reset if an armed trial aborts or misses its expected reset. If the
bench is interrupted before reboot, assert NRST or power-cycle before loading a different
image. The reported resets in the earlier RTC and CAN runs alone do not identify the cause.

QT Py self-tests use the board's `product_string` and `selftest_serial_string` for CDC,
giving the product string `Adafruit QT Py CH32V203` and serial `CH32V-SELFTEST`.

The retained state at each watchdog and RTC CDC write is:

| CDC write | State before queueing |
| --- | --- |
| Watchdog reset verdict, fallback tag, both reset-cause lines, TooEarly, OutOfRange, early-feed result, and WDGA check | Pending reset report with completed stage, next stage, and line checkpoint |
| Watchdog start prompt and software-IWDG option failure | Selected trial ready |
| IWDG start error and its elapsed/register diagnostics | IWDG ready for retry |
| WWDG invalid-window PASS and tick-rate diagnostics | WWDG late ready for retry |
| Watchdog command error | The pending report or selected trial remains retained |
| RTC Busy, expired write, resync, three LSI lines, alarm replacement, alarm, SourceLocked, and LotDependent | Initial trial ready |
| RTC reset prompt | Reset pending with counter and backup values prepared |
| RTC init recovery, counter retention, and backup retention | Retention snapshot and line checkpoint pending |
| RTC command error | The initial trial, pending reset, or retention report remains retained |

An accepted invalid WWDG window retains `invalid_window` before requesting reset.
An armed trial records a specific abort tag for IWDG evidence, negative-feed evidence,
early-feed evidence, or elapsed-sample writes. Missing expiry keeps its separate tag.

## Startup defaults and peripheral admission

[CH32V startup](ch32v-startup.md) maps each entry point to its profile and lists each driver's
clock and deadline requirements. The per-operation rules here cover peripheral state, claims,
DMA ordering and cleanup after admission.

## Prior art

- `port/stmicro/stm32/src/hals/STM32F103/adc.zig`, `rtc.zig`, `backup.zig`, `power.zig` and
  `port/stmicro/stm32/src/hals/common/timer_v1.zig`: the ancestor peripherals (same register
  layout family). Reused: register sequences and the timer channel model. Differs: their
  `RTOFF`, `RSF` and calibration polls are unbounded; here every wait has a deadline.
- `port/raspberrypi/rp2xxx/src/hal/adc.zig`, `pwm.zig`, `flash.zig`, `watchdog.zig`, `rtc.zig`:
  the HAL shape this tree already uses for these peripherals (comptime instances, error sets).
- `port/espressif/esp/src/hal/twai.zig` and `examples/espressif/esp/src/selftest_twai.zig`: CAN
  names and a self-test that loops back without a transceiver. Differs: interrupt-driven receive
  and three transmit mailboxes instead of one.
- `port/wch/ch32v/src/hals/dma.zig`: channel-to-peripheral validation (`Peripheral.validate_channel`)
  reused for ADC and timer DMA. ADC, timers and public DMA clients share channel reservations
  for DMA1 and DMA2 channels 1–7. The timer driver also handles DMA2 channels 8–11.
  SDIO reserves DMA2 channel 4 before programming its data path. Hardware clearing EN
  after a transfer error does not release the software reservation.
- `port/wch/ch32v/src/hals/time.zig`: common deadline timeline backed by the selected
  TIM2 or SysTick counter.
- `port/wch/ch32v/src/hals/usbd.zig`: the packet-memory allocator, the BTABLE (sized to
  the endpoints in use by `PolledConfigured`, to `max_endpoints_count` by the legacy `Polled`), and
  the smaller limit with CAN. `Polled` does not compile with CAN.
- WCH EVT library (`ch32v20x_adc.c`, `_tim.c`, `_flash.c`, `_iwdg.c`, `_wwdg.c`, `_rtc.c`, `_bkp.c`,
  `_can.c`, `_dbgmcu.c`): register sequences and undocumented behaviour; the defects listed under
  Invariants are not copied.
- [`kv-store.md`](kv-store.md): the flash backend contract a later CH32V backend would meet.

## Shared patterns

- [Interrupt handling and ISR routing](interrupts.md): vector table generation and HAL-owned
  default handlers, used for the shared USB/CAN vectors.
- [Base driver interfaces](base-interfaces.md): `BlockMemory` (flash), `ClockDevice` and `DateTime`
  (RTC) are candidates once the HAL drivers exist; not part of this design.
- [USB device stack](usb-device.md): the USBD backend whose packet memory, BTABLE and interrupt
  masks change for CAN coexistence.

## Evidence

The shared foundations have host tests for deadline arithmetic and polling, peripheral
claims, DMA1 boundaries, and flag masks. The peripheral drivers are to be checked by the host
tests named in the CAN spec table and by the self-tests in the bench plan, run on the QT Py CH32V203.
`temperature_c` gets a host test against the SDK's integer formula (`adc: temperature falls as voltage rises`), since the
bench's datasheet tolerance window cannot tell a sign error near the reference temperature. V30x builds are
compile-only until a bench board runs them; a PR that ships them says so.

## Open questions

- Should the SDK's ADC calibration offset be on by default, given that the RM does not document it?
- The first QT Py `selftest_adc` sweep found Vrefint stable at the earliest measured sample with
  register and call overhead. A single board at room temperature does not establish a setup
  bound. Keep the provisional interval until there is evidence across operating conditions.
  Neither the RM nor DS V2.7 specifies a `TSVREFE` setup time.
- The beyond-R0WAIT flash fetch stall and the block erase deadline still need characterization.
  Use the SysTick-profile `selftest_flash` measurements.
- CH32V103: a time base first (the V103 HAL starts no clock today, and its SVD models no SysTick
  counter), then these drivers for the V103.
- The V208 and V30x datasheets (CH32V208DS0, CH32V307DS0) are not read: their
  LSI bounds, zero-wait sizes, program/erase limits and flash and ADC timings use the V203 figures
  or the nominal size until they are.
- The existing `dma.zig` users (SPI, I2C, USART) do not apply the DMA1 boundary rule.
- Dual ADC mode (the only path for ADC2 results to DMA, RM §12.2.7) is out of scope; ADC2 is
  single-conversion and polled only.
- The SDK's CAN filter copy reads undocumented `0x40022030` and probes `0x400250A0`; which silicon
  needs it, and whether it truly writes USB packet memory bytes 256-383, is unconfirmed.
- The SDK's `Stop_Mode_RtcWakeUp` example reads undocumented `0x4002203C` and sets reserved
  `FLASH_CTLR` bit 23; not mirrored until explained (stop mode is out of scope here).
- `DBGMCU` is a CSR per RM §34.2.1, but the V20x SVD models a memory-mapped `DBG` block at
  0xE000D000 with other bit positions, and the V30x SVD has none; `debug_freeze` uses the CSR.
- Kv-store backend on CH32V flash (erased value `0xE339`, 256 B pages) is a follow-up.
- An interrupt-driven timer capture API and ADC analog-watchdog and injected-group support are
  follow-ups.
