# WCH CH32V ADC, timers, flash, watchdogs, RTC and CAN (design)

Covers: port/wch/ch32v/src/hals/, port/wch/ch32v/src/cpus/main.zig, port/wch/ch32v/src/boards/, examples/wch/ch32v/

## Purpose

HAL drivers for the CH32V peripherals that issue #189 lists as missing: ADC, timers (PWM, input
capture, output compare, encoder, timer synchronisation), on-chip flash programming, the
independent and window watchdogs, RTC with backup registers, reset cause, and CAN. One API serves
CH32V20x and CH32V30x where the hardware is shared; the difference tables below say where it is
not. Each driver uses the chip's own acceleration: ADC scans by DMA, timer DMA requests and
burst transfers, 256-byte fast flash pages, CAN hardware filters and receive FIFOs.

This is a design: none of the files under "Code map" exists yet. It does not cover the DAC, TKEY,
OPA, the user option bytes (read protection, write protection, IWDG hardware mode), dual ADC mode,
or time-triggered CAN.

The CH32V103 drivers are not part of #189's PRs: the V103 has no deadline clock, and every driver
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

Planned files, all in `port/wch/ch32v/src/hals/`, exported from `ch32v20x.zig` and `ch32v30x.zig`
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
- `irq_share.zig`: the handlers for vectors 35 and 36, shared by USBD and CAN1 on V20x and V30x.
- `dma_bounds.zig`: the DMA1 address-boundary check used by every DMA1 user here (DMA1 boundary
  rule under Invariants).
- `clocks.zig:peripheral`: gains `CAN1`, `CAN2`, `BKP`, `PWR`, `WWDG`, `TIM5`..`TIM10`.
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
- **Deadline type.** A caller bounds a wait with `timeout: mdf.time.Duration` (written `timeout` in
  the sketches below; "the caller's deadline" in the prose is the deadline formed from it). At
  entry the driver turns it into an `mdf.time.Deadline` on the polled SysTick clock below and waits
  with `time.wait_until_ready`, passing that clock as `now`. The tree's other drivers build their
  `mdf.time.Deadline` from `time.get_time_since_boot` (`spi.zig:begin_transfer`); a caller-built
  deadline would be on that TIM2 timebase, which these waits do not read, so the API takes a
  duration instead.
- **Deadline margin.** The datasheet gives typical times only (DS V2.7 Tables 4-17 and 4-27). A
  deadline derived from a typical figure is 4× that figure; a deadline derived from a minimum clock
  frequency (LSI) uses the minimum with no further margin.
- **A deadline from a clock the caller configures is computed from the configured clock.** ADCCLK
  (from PCLK2 and `ADCPRE`), RTCCLK (from `RTCSEL`, the HSE frequency and divider) and the CAN bit
  rate (from `Timing`) are read from the configuration the call runs under, never from a fixed
  figure for one setting. Nominal clocks (HSE, LSE, PCLK) take the 4× margin; LSI takes its
  minimum.
- **The deadline clock needs no interrupt.** `time.get_time_since_boot` needs the TIM2 interrupt
  (`time.zig` doc comment). A wait that may run with interrupts masked or while flash fetches stall
  (flash, early boot, an ISR) reads SysTick through PR #188's `time.PolledClock`. Drivers never call
  `PolledClock.init`: it calls `init_delay_counter`, which zeroes `STK_CNTL`/`STK_CNTH` under any
  running `delay_us`. They build the value from `clocks.get_freqs().hclk` and only read the counter,
  which `time.init` has already started. Until #188 merges, these drivers read the SysTick counter
  directly the same way. `PolledClock`'s doc comment ("for foreground-only firmware … Do not also
  initialize the TIM2 boot clock") is about `PolledClock.init`; read-only use of the counter beside
  the running TIM2 clock, as here, supersedes it, and PR1 updates that comment to say so.
- **Check every error flag, then read back.** After each flash operation the driver checks `EOP`
  and `WRPRTERR` and compares the target with the intended bytes (RM §32.5.3 step 5). The
  CH32V20x/V30x `FLASH_STATR` has no programming-error flag (RM §32.4.3 lists BSY, WRBSY,
  WRPRTERR, EOP, EHMODS), so the read-back is the only check against a failed program. RTC writes
  end on `RTOFF` (RM §6.2.3 step 5); watchdog configuration reads back `PSCR`/`RLDR` once `PVU`/`RVU`
  clear (RM §7.3.4).
- **Flag clears are a whole-register write with a named mask per register**, never a
  read-modify-write: the cleared flag gets the clearing value, every other write-to-clear flag in
  the register gets the value that leaves it alone, every RW control bit gets its current value,
  and every write-1 action bit gets 0. The registers here that mix kinds:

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
  set. The IWDG and WWDG have no `deinit` (neither can be stopped, RM §7.2.1, §8.3.1), so their
  claim lasts until reset.
- **No DMA write after return.** Every DMA user here leaves with the DMA channel's `EN` cleared
  first and then the peripheral's request bit (ADC `DMA`, timer `CCxDE` or `UDE`) cleared, before it
  returns: `scan`, `capture_dma` and `burst_dma` on every path, `Timeout` and errors included;
  `start_continuous` on its error paths, and the ring it arms on success stays the hardware's until
  `Continuous.stop` or `latest`'s abort returns. So no request that arrives later moves data into or
  out of a caller's buffer (same class as the `spi.zig` DMA defects in
  [`base-interfaces.md`](base-interfaces.md), #78). On a transfer error the hardware has already
  cleared `EN` (RM §11.2.1); the request bit is still cleared by the driver.
- **TIM2 stays the HAL's clock while it is the HAL's clock.** `hal.timer` refuses TIM2 at compile
  time while `hal.default_interrupts.TIM2 != null`. Firmware that uses `time.PolledClock` and
  removes the default handler (`overwrite_hal_interrupts`) may claim TIM2. App handlers on TIM2
  are already a compile error (`cpus/main.zig:generate_vector_table`).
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
pub const Error = error{ Timeout, ClockTooFast, InvalidSequence, InvalidConfig, Busy,
                         DmaTransferFailed, DmaBoundary, Overrun, NoData };

pub fn Adc(comptime unit: enum { adc1, adc2 }) type { // adc2: compile error where the chip has one ADC
    fn init(config: Config) Error!@This();          // claim, power, tSTAB, calibrate (internal deadlines)
    fn read(self, ch: Channel, timeout) Error!u12;  // one regular conversion, polled EOC
    fn scan(self, comptime dma: hal.dma.Channel, chans: []const Channel,
            out: []u16, timeout) Error!void;         // adc1 only: SCAN + DMA, one pass
    fn start_continuous(self, comptime dma: hal.dma.Channel, chans: []const Channel,
            ring: []u16) Error!Continuous;           // adc1 only: SCAN+CONT + circular DMA
    fn enable_internal(self) void;                   // TSVREFE (adc1 only), starts the settle time
    fn deinit(self) void;
};
pub const Continuous = struct {
    fn latest(self, out: []u16) Error!void;          // copies the last complete pass
    fn stop(self) Error!Adc(.adc1);                  // back to idle, hands the ADC back
};
pub fn temperature_c(mv: i32) i32;                   // factory reference word 0x1FFFF720, SDK formula
```

### Rules

- ADCCLK ≤ 14 MHz (RM §12.2.2 item 2, DS V2.7 Table 4-27); `init` picks `ADCPRE` from PCLK2 and
  returns `ClockTooFast` if no divider meets it.
- Power on, wait tSTAB (1 µs, DS V2.7 Table 4-27), then calibrate (RM §12.2.2 items 1 and 4):
  `ADON` for at least two ADCCLK cycles, `RSTCAL` until clear, `CAL` until clear. Calibration takes
  tCAL = 100 ADCCLK (DS V2.7 Table 4-27); each poll's deadline is 4× its figure.
- Calibrate with the buffer off, before setting `BUFEN` or `TSVREFE`: with `TSVREFE` or `TKENABLE`
  set the buffer is forced on, and the RM asks for calibration with the buffer off (RM §12.3.2
  `BUFEN` note 1). So `init` writes `BUFEN` and `PGA` from `Config` only after calibration. The
  gain needs the buffer (RM §12.3.2 `PGA` note): `gain` other than `x1` with `buffer = false` is
  `InvalidConfig`.
- With the buffer on, the RM advises sample times of at least 7.5 cycles (RM §12.3.2 `BUFEN`
  note 2); `init` returns `InvalidConfig` for `buffer = true` with `c1_5`.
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
  4. Copy C into `out`.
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
  The ADC stays powered and calibrated.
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
  - The temperature sensor and Vrefint want 17.1 µs of sampling (RM §12.2.6; DS V2.7 Tables 4-5
    and 4-30), which is `c239_5` at 14 MHz ADCCLK (DS V2.7 Table 4-28); the call raises the
    internal channel's `SMP` to the smallest setting that meets 17.1 µs at the ADCCLK `init`
    chose.
  - While `TSVREFE` forces the buffer on, the call raises every channel's `SMP` to at least
    `c7_5` (RM §12.3.2 `BUFEN` note 2).
  - `TSVREFE` 0→1 needs a setup time (RM §12.2.6 note) for which neither the RM nor DS V2.7 gives
    a figure. `enable_internal` records the SysTick time; the call waits until
    `internal_settle_us` has passed since then before it starts converting: `read` and `scan`
    within the caller's deadline, `start_continuous` (no timeout) for at most the constant, a wait
    whose length the driver fixes. The constant is set from the bench measurement in
    `selftest_adc` (Timing budget, Open questions).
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

The SDK's `Get_CalibrationValue` (`ch32v20x_adc.c`) runs `RSTCAL`/`CAL` ten times, sorts the codes
and derives a signed offset (D8/D8W: 2048 minus the mean of the middle six; D6: a split around 1536
for the 1024 and 2048 references), and every ADC example adds it to each raw result. The RM says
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
| `continuous_dma` | SCAN+CONT, DMA circular | `start_continuous` | `Continuous.stop`; TEIF seen by `latest` → abort sequence → `stopped` | foreground (`Continuous`); hardware writes the ring |
| `stopped` | powered, no conversion, DMA off | `latest` returning `DmaTransferFailed` | `Continuous.stop` (hands the ADC back, `idle`) | foreground (`Continuous`) |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `phase` | foreground | foreground | single owner; `Continuous` holds the ADC while running |
| ring buffer | DMA | foreground (`latest`, by copy) | `HTIF`/`TCIF` cleared before the `CNTR` read; the flag of the half holding the position set after the copy → `Overrun`, copy discarded |
| `has_pass` | `latest` | `latest` | single owner (`Continuous`); replaces `HTIF` as the first-pass latch |
| `offset` | `init` | conversions | written once |
| settle start time | `enable_internal` | `read`, `scan`, `start_continuous` | single owner |
| `claimed` | `init` (set), `deinit` (clear) | `init` | critical section |

| Event | `single` | `scan_dma` | `continuous_dma` | Cleared |
| --- | --- | --- | --- | --- |
| EOC | result ready | consumed by DMA | consumed by DMA | before each `read` start: `EOC` written 0 and `RDATAR` read once; after: by the `RDATAR` read (RM §12.3.1) |
| EOC after `stop` (conversion in flight) | n/a | n/a | latched, no DMA consumer | by `Continuous.stop` after DMA is off: `EOC` written 0, `RDATAR` read |
| DMA HTIF | n/a | ignored | first half complete: sets `has_pass` once; set after `latest` step 2 while the position was in the first half (the second being copied) → `Overrun` | before arming (`scan`, `start_continuous`); by `latest` step 2 (`CHTIFx`) |
| DMA TCIF | n/a | done | second half complete: sets `has_pass` once; set after `latest` step 2 while the position was in the second half (the first being copied) → `Overrun` | before arming; by `latest` step 2 (`CTCIFx`) |
| DMA TEIF | n/a | `DmaTransferFailed` after the abort sequence | `DmaTransferFailed` from `latest` after the abort sequence | before arming; `CGIFx` in the abort sequence |
| deadline passes | n/a | `Timeout` after the abort sequence | n/a (no deadline) | n/a |

| Call | `off` | `idle` | `single` | `scan_dma` | `continuous_dma` | `stopped` |
| --- | --- | --- | --- | --- | --- | --- |
| `init` | run | `Busy` (claimed) | `Busy` | `Busy` | `Busy` | `Busy` |
| `read`, `scan`, `start_continuous` | compile-time unavailable (no handle) | run | n/a (blocking) | n/a (blocking) | unavailable: `Continuous` holds the handle | unavailable |
| `Continuous.latest` | n/a | n/a | n/a | n/a | run | `DmaTransferFailed` again |
| `Continuous.stop` | n/a | n/a | n/a | n/a | run | run (hands back) |
| `deinit` | n/a | run | n/a | n/a | unavailable: `stop` first | unavailable: `stop` first |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| ADCCLK maximum | 14 MHz | RM §12.2.2 item 2, DS V2.7 Table 4-27 | `init` divider |
| conversion time | sample time + 11 ADCCLK, at the ADCCLK `init` chose | RM §12.2.2 item 5 | `single` and `stop` waits (one pass, 4× margin) |
| sample time choices | 1.5 to 239.5 ADCCLK; ≥ 7.5 with buffer | RM §12.3.4, §12.3.2 `BUFEN` note 2 | `SampleTime`, `InvalidConfig` |
| ADON before CAL | ≥ 2 ADCCLK | RM §12.2.2 item 4 | `init` |
| tSTAB | 1 µs | DS V2.7 Table 4-27 | `init` |
| tCAL | 100 ADCCLK at the ADCCLK `init` chose (deadline 400) | DS V2.7 Table 4-27 | `init` |
| internal channel sampling | 17.1 µs (`c239_5` at 14 MHz) | RM §12.2.6, DS V2.7 Tables 4-5, 4-28, 4-30 | `read`, `scan`, `start_continuous` of `.temperature`, `.vrefint` |
| `TSVREFE` setup time | no figure in RM or DS V2.7 | bench measurement (`selftest_adc`) | `internal_settle_us` |
| Vrefint | 1.17-1.23 V | DS V2.7 Table 4-5 | self-test range |
| temperature sensor | Avg_Slope 3.8/4.3/4.7 mV/°C (negative coefficient), V25 1.34/1.40/1.46 V, ±12 °C after calibration | DS V2.7 Table 4-30 | `temperature_c`, self-test range |
| temperature reference | V_ref (mV) low half-word, T_ref (°C) high half-word of 0x1FFFF720 | SDK `TempSensor_Volt_To_Temper` (not in the RM or DS V2.7) | `temperature_c` |

## Timers

### API sketch

```zig
pub const Instance = enum { tim1, tim2, tim3, tim4, tim5, tim6, tim7, tim8, tim9, tim10 };
pub const Error = error{ OutOfRange, ChannelUnavailable, Timeout, Busy, Overcapture,
                         DmaTransferFailed, DmaBoundary };

pub fn Timer(comptime t: Instance) type {   // compile error: absent on the chip, or TIM2 owned by hal.time
    fn init(base: struct { prescaler: u16, period: u16 (u32 for 32-bit TIM5),
                           mode: CountMode = .up }) Error!@This(); // claims the timer: Busy
    fn init_frequency(hz: u32, resolution: u32) Error!@This(); // claims; picks PSC/ARR from CK_INT
    fn deinit(self) void;                               // stops the counter, releases the claim
    fn pwm(self, ch: Ch, cfg: PwmConfig) Error!void;   // OCxM PWM1/2, OCxPE, ARPE, UG
    fn set_compare(self, ch: Ch, value: u16) void;      // takes effect at the next update
    fn capture(self, ch: Ch, cfg: CaptureConfig) Error!void; // source .direct/.indirect/.trc, edge, filter, prescaler
    fn read_capture(self, ch: Ch, timeout) Error!u16;   // CCxIF, overcapture → error.Overcapture
    fn capture_dma(self, ch: Ch, comptime dma: hal.dma.Channel, out: []u16, timeout) Error!void;
    fn encoder(self, mode: enum { ti1, ti2, ti12 }, filter: u4) Error!void;
    fn master(self, trgo: enum { reset, enable, update, cc1, oc1ref, oc2ref, oc3ref, oc4ref }) void;
    fn slave(self, trigger: Trigger, mode: enum { reset, gated, trigger, external_clock }) Error!void;
    fn burst_dma(self, comptime dma: hal.dma.Channel, first: Reg, count: u5, data: []u16,
                 timeout) Error!void;                   // update-driven; waits for the transfer to complete
    fn start(self) void; fn stop(self) void; fn count(self) u16;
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

A `slave(.{ .timer = .tim3 })` that the table does not connect, or that names a timer absent on the
chip (Family differences), is a compile error.

### Rules

- PWM follows RM §15.3.5: PWM mode in `OCxM`, `OCxPE=1`, `ARPE=1`, then `UG` before the counter
  starts. The SDK examples leave `OCxPE` clear; the HAL follows the RM so a duty change never
  produces a glitch period.
- Advanced timers (TIM1/8/9/10) drive no output until `BDTR.MOE` is set (RM §14.3.6, §14.4.18);
  `pwm` on them sets `MOE` and takes the break and dead-time settings from `PwmConfig`.
- `CK_INT` is PCLK1 for general timers and PCLK2 for advanced ones (RM §15.2.2 item 4), doubled
  when the APB prescaler is not 1 (RM §3.3.1 clock tree; `time.zig:init` already applies it).
- Capture flags: `read_capture` clears `CCxOF` and `CCxIF` (`TIMx_INTFR` mask, Invariants) when the
  channel is armed by `capture`, so an edge from before the call is not reported; it waits for
  `CCxIF`, reads `CHxCVR` (which also clears `CCxIF`, RM §15.4.5), and reports `Overcapture` when
  `CCxOF` was set, clearing it. `capture_dma` clears `CCxOF` and the DMA flags before arming and
  reports `Overcapture` if `CCxOF` is set at the end (Design tables: timer DMA).
- Timer DMA requests come from RM §11.2.3 Table 11-2 (DMA1) and Table 11-3 (DMA2 for TIM5-10);
  `capture_dma` and `burst_dma` check the channel at comptime as `dma.zig:Peripheral` does today,
  apply the DMA1 boundary rule (Invariants) to `out` and `data` at run time, and clear the
  channel's DMA flags before arming.
- Burst DMA uses `DMACFGR` `DBA` (first register) and `DBL+1` transfers through `DMAADR`
  (RM §14.4.19-14.4.20, §15.4.23-15.4.24), driven by the update DMA request (`UDE`): each update
  moves `count` registers, so `data.len` is a multiple of `count`, else `OutOfRange`.
- Abort (Invariants, no DMA write after return): `capture_dma` and `burst_dma` on `Timeout` or
  `DmaTransferFailed`, and on completion, clear the DMA channel's `EN` first, then the request bit
  (`CCxDE` or `UDE`), then the channel's DMA flags with `CGIFx`, before they return. `burst_dma`
  stopped by `Timeout` may have written part of a burst: the registers from `first` on hold a mix of
  old and new values, and the error says only that the burst did not complete.
- Encoder mode per RM §15.3.7; the counter wraps at `ATRLR`, so `count` is modular and the caller
  extends it.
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
| `idle` | counting or stopped, no DMA request enabled | `init`, end of `capture_dma`/`burst_dma` | `capture_dma`, `burst_dma` | foreground |
| `capture_dma` | each CCx edge requests DMA, which moves `CHxCVR` into `out` | `CCxDE=1` after the channel is armed | TCIF, `Timeout` or TEIF → abort sequence (Rules) → `idle` | foreground; hardware writes `out` |
| `burst_dma` | each update requests DMA, which moves `count` half-words between `data` and the registers from `first` | `UDE=1` after `DMACFGR` and the channel are armed | TCIF, `Timeout` or TEIF → abort sequence → `idle` | foreground; hardware reads or writes `data` |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `out`, `data` | DMA (capture, burst read) or foreground (burst write) | foreground after return, DMA | DMA `EN` cleared, then the request bit, before every return |
| `claimed` | `init`, `init_frequency` (set), `deinit` (clear) | `init`, `init_frequency` | critical section |
| `DMACFGR` | `burst_dma` | hardware | written only in `idle`, before `UDE` is set |

| Event | `capture_dma` | `burst_dma` | Cleared |
| --- | --- | --- | --- |
| CCx edge (DMA request) | DMA reads `CHxCVR`, which clears `CCxIF` (RM §15.4.5) | n/a | by the DMA read |
| `CCxOF` | a capture was overwritten before DMA read it: `Overcapture` at the end, data kept | n/a | before arming, and after it is reported (`TIMx_INTFR` mask) |
| update (DMA request) | n/a | one burst of `count` transfers | hardware |
| DMA HTIF | ignored | ignored | `CGIFx` before arming and at exit |
| DMA TCIF | done: exit sequence, then `Overcapture` check | done: exit sequence | `CGIFx` before arming and at exit |
| DMA TEIF (hardware cleared `EN`) | request bit cleared, `DmaTransferFailed` | same | `CGIFx` at exit |
| deadline passes | abort sequence, `Timeout`; `out` holds the captures before the abort | abort sequence, `Timeout` | n/a |

| Call | `idle` | `capture_dma` | `burst_dma` |
| --- | --- | --- | --- |
| `capture_dma`, `burst_dma`, `read_capture` | run | n/a (blocking) | n/a (blocking) |
| `pwm`, `capture`, `encoder`, `master`, `slave`, `set_compare`, `start`, `stop`, `count` | run | n/a (blocking) | n/a (blocking) |
| `init`, `init_frequency` | `Busy` (claimed) | `Busy` | `Busy` |
| `deinit` | run | n/a | n/a |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| capture rate | set by the input signal | caller | caller's `timeout` |
| burst length | `DBL+1`, at most 18 transfers (RM §14.4.19 lists up to 18; §15.4.23 gives no list, the same limit is applied) | RM §14.4.19, §15.4.23 | `count` range, `OutOfRange` |

## Flash

### API sketch

```zig
pub const erased_halfword: u16 = 0xE339;      // RM §32.5.7 note
pub const erased_word: u32 = 0xE339E339;
pub const page_size = 256;
pub const block_size = 32 * 1024;             // BER32
pub const Error = error{ OutOfRange, Misaligned, Overlap, Locked, WriteProtected, Busy,
                         VerifyFailed, Timeout, EnhancedReadActive, ClockTooFast };

pub const Region = struct {
    pub fn init(start: u32, len: u32) Error!Region; // claims the controller (Busy); page-aligned,
                                                    // inside the part's flash, outside the running image
    pub fn erase_page(self, offset: u32) Error!void;
    pub fn erase_block(self, offset: u32) Error!void;           // 32 KB; see the TIM2 rule
    pub fn program_page(self, offset: u32, data: *const [page_size]u8) Error!void;
    pub fn read(self, offset: u32, out: []u8) Error!void;       // OutOfRange, Busy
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
  between them. These two spans are the only ones the driver masks.
- Exit enhanced read mode first (clear `EHMOD`, set `RSENACT`, RM §32.3 note 1); `EHMODS` still
  set afterwards is `EnhancedReadActive`.
- Flash access clock ≤ 60 MHz (RM §32.4.4 `SCKMOD` note; DS V2.7 Table 4-17 Fprog). The access
  clock is HCLK with `SCKMOD=1` and HCLK/2 with `SCKMOD=0`: DS V2.7 Table 4-17 note 1 says the clock
  comes from HCLK, where RM §32.4.4 names SYSCLK; they agree when the AHB prescaler is 1, and the
  driver follows the datasheet. The driver returns `ClockTooFast` when the access clock exceeds
  60 MHz; it does not change `SCKMOD` or HCLK. RM §32.1 note 2 also asks for HCLK/2 around user and
  vendor word access above 120 MHz SYSCLK; option bytes are out of scope.
- Fast page program (RM §32.5.6): wait BSY clear, clear `EOP` and `WRPRTERR`, set `FTPG`, 64 word
  writes each after `WRBSY` clears, `PGSTRT`, wait BSY, check `EOP`/`WRPRTERR`, clear `EOP`, clear
  `FTPG`, read back. The RM does not ask for the 64-word load to be uninterrupted (each word waits
  on `WRBSY`), so it runs with interrupts enabled.
- Fast erase (RM §32.5.7): clear `EOP` and `WRPRTERR`, `FTER` (256 B) or `BER32` (32 KB),
  `FLASH_ADDR`, `STRT`, wait BSY, check flags, read back for `erased_word`.
- While BSY is set no flash register may be written (RM §32.5.3 note).
- Erase functions must run from the zero-wait area (RM §32.2.1 note). The driver's program and
  erase functions live in a linker section placed at the start of flash; the build checks that
  the section ends below the smallest R0WAIT the part can be configured to (DS V2.7 Table 2-1
  notes 1 and 2).
- Interrupts stay enabled while BSY is set. The cost: while BSY, an instruction fetch from flash,
  including an ISR that lives in flash, may stall until BSY falls. This is a hypothesis (the RM does
  not say), and it may differ between code inside R0WAIT and code beyond it: the zero-wait area
  appears to be loaded into a fast copy at boot (DS V2.7 Table 4-16-1 note 2 counts a code load time
  that depends on the zero-wait area's size). `selftest_flash` measures both (Timing budget,
  Evidence). Under the hypothesis, an ISR can be held off for up to a whole operation: a CAN receive
  FIFO overruns under traffic during a page erase (16 ms typical against a 141 µs FIFO budget at 1
  Mbit/s), and `RxOverrun` reports it.
- Erase times: DS V2.7 Table 4-17 gives 16 ms typical for a 256 B page erase and the same 16 ms for
  a 4 KB sector erase, so erase time does not scale with the erased size. Neither the RM nor DS V2.7
  gives a figure for the 32 KB `BER32` erase. The driver assumes at most 8 × the sector figure
  (32 KB is 8 sectors): 128 ms typical, deadline 512 ms. This is an assumption; `selftest_flash`
  times `erase_page` and `erase_block`, and the measured figure replaces it.
- TIM2 boot clock: `time.get_time_since_boot` counts at most one pending TIM2 rollover, and
  rollovers are 65.5 ms apart (`time.zig`). If fetches of the TIM2 handler stall while BSY, the
  handler is held off for the whole operation. A page program (deadline 8 ms) or page erase
  (deadline 64 ms) ends before a second rollover can be missed; a block erase under the assumed
  128 ms typical does not. So `erase_block` is a compile error while
  `hal.default_interrupts.TIM2 != null`, as a conservative default until the bench numbers exist.
  The rule is dropped, and the doc says so, if `selftest_flash` shows either that a handler placed
  beyond R0WAIT is not held off during `erase_block`, or that `erase_block`'s measured time with the
  4× margin stays below 65.5 ms. A result for the handler inside R0WAIT alone does not drop it: the
  build does not place the TIM2 handler there.
- Deadlines use the polled clock (Invariants), so a stalled TIM2 ISR does not stretch them.
- Re-lock (`LOCK`, `FLOCK`) on every exit path, errors included, except `Timeout` with BSY still
  set: no flash register may be written then (RM §32.5.3 note), so the call sets `cleanup_pending`,
  leaves the mode bit and the unlocked state, and returns `Timeout`. The next call on the controller
  (`erase_*`, `program_page`, `deinit`) waits for BSY to clear under its own deadline, clears the
  mode bit, re-locks and clears `cleanup_pending` before its own work; `read` returns `Busy` while
  BSY is set.
- The write-protect unit is stated twice and differently: RM §32.1 note 1 says 4 KB (32 pages),
  RM §32.4.7 says 4 KB (16 pages). 4 KB / 256 B is 16 pages; the driver reads `FLASH_WPR` per 4 KB
  and returns `WriteProtected` before starting.

### Design tables: flash program and erase

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `locked` | nothing | reset, end of every call except a `Timeout` with BSY set | unlock sequence | foreground |
| `unlocked` | nothing | `KEYR`+`MODEKEYR` keys (interrupts masked per key pair) | `FTPG`/`FTER`/`BER32` | foreground |
| `filling` | taking 64 words, `WRBSY` per word | `FTPG` | 64th word accepted | foreground |
| `busy` | programming or erasing, BSY=1 | `PGSTRT` or `STRT` | BSY falls, or Timeout → `timed_out` | hardware |
| `checking` | nothing | BSY clear | flags + read-back done → `locked` | foreground |
| `timed_out` | BSY may still be set; unlocked, mode bit set, `cleanup_pending` | `Timeout` in `busy` | the next `erase_*`, `program_page` or `deinit`: BSY clear, mode bit cleared, re-locked → `locked` | foreground (next call) |

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `in_progress` flag | the calling context | any context | set at entry by an atomic swap; a second caller (an ISR) gets `Busy` |
| `claimed` | `Region.init` (set), `Region.deinit` (clear) | `Region.init` | critical section; one `Region` at a time |
| `cleanup_pending` | the call that timed out (set), the next call (clear) | every call | `in_progress` |
| `FLASH_CTLR` mode bits | the call holding `in_progress` | hardware | `in_progress`; key pairs masked |
| target page | hardware | foreground (read-back) | BSY clear before read |

| Event | `filling` | `busy` | `checking` | Cleared |
| --- | --- | --- | --- | --- |
| WRBSY falls | write next word | impossible | impossible | hardware |
| BSY falls | impossible | → `checking` | n/a | hardware |
| EOP | impossible | success candidate | must be set | by writing 1: before `PGSTRT`/`STRT`, and after reading it |
| WRPRTERR | possible on a protected address | → `WriteProtected` | report | by writing 1, before starting |
| BSY still set at deadline | n/a | `Timeout`, → `timed_out`: no register written, the next call finishes the cleanup | n/a | by the next call (`cleanup_pending`) |
| interrupt during the call | runs (fetch may stall while BSY) | runs (fetch may stall) | runs | n/a |

| Call | `locked` | `timed_out` (no call in progress) | any other phase |
| --- | --- | --- | --- |
| `Region.init` | run, or `Busy` while a `Region` is claimed | `Busy` (claimed) | `Busy` |
| `erase_page`, `erase_block`, `program_page` | run | cleanup first (BSY wait under its own deadline, `Timeout` if still set), then run | `Busy` (an ISR calling while a foreground call is in progress) |
| `read` | run | `Busy` while BSY is set, else cleanup, then run | `Busy` |
| `Region.deinit` | run | cleanup first (`Timeout` if BSY stays set; the claim is kept) | `Busy` |

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| page | 256 B, 64 words | RM §32.5.6 | `program_page` |
| block erase | 32 KB | RM §32.5.7 | `erase_block` |
| flash access clock | ≤ 60 MHz | RM §32.4.4 `SCKMOD`, DS V2.7 Table 4-17 | `ClockTooFast` |
| page program | 2 ms typical; deadline 8 ms | DS V2.7 Table 4-17 | `program_page` |
| page erase | 16 ms typical; deadline 64 ms | DS V2.7 Table 4-17 | `erase_page` |
| 4 KB sector erase | 16 ms typical (no driver call uses it) | DS V2.7 Table 4-17 | basis of the block-erase assumption |
| 32 KB block erase | no RM or DS figure; assumed at most 8 × sector erase = 128 ms typical; deadline 512 ms | assumption from DS V2.7 Table 4-17, replaced by the `selftest_flash` measurement | `erase_block`, the TIM2 rule |
| ISR fetch stall while BSY | hypothesis: up to the whole operation, possibly not for code in R0WAIT | bench measurement (`selftest_flash`), handlers inside and beyond R0WAIT | the TIM2 rule, CAN overrun cost |
| TIM2 rollover spacing | 65.5 ms | `time.zig` | the TIM2 rule |

## Watchdogs and reset cause

### API sketch

```zig
pub const iwdg = struct {
    pub fn start(cfg: struct { timeout_us: u32, bound: enum { at_least, at_most } })
        error{ OutOfRange, Timeout, Busy }!void;                     // claims until reset; PR + RL from the LSI bounds
    pub fn feed() void;                                              // 0xAAAA
};
pub const wwdg = struct {
    pub fn start(cfg: struct { prescaler: u2, window: u7, counter: u7 })
        error{ OutOfRange, Busy }!void;                              // claims until reset
    pub fn feed(counter: u7) error{ TooEarly, OutOfRange }!void; // refuses outside the window
    pub fn take_early_warning() bool;               // EWIF
};
pub const ResetCause = packed struct { pin, por, software, iwdg, wwdg, lockup: bool };
pub fn reset_cause() ResetCause;   // RCC_RSTSCKR bits 26-30, EXTEN_CTR.LKUPRST
pub fn clear_reset_cause() void;   // RMVF, then LKUPRST write-1
```

### Rules

- IWDG: `0x5555` unlocks `PSCR`/`RLDR`, `0xCCCC` starts, `0xAAAA` feeds; timeout is
  (RL+1) × prescaler / f_LSI, prescaler 4..256, RL 12 bits (RM §7.2.1, §7.3). LSI is 25 to 60 kHz on
  V203x6/x8 and 25 to 45 kHz on V203RB (DS V2.7 Table 4-14), so `start` computes `at_least` at the
  fastest LSI and `at_most` at the slowest. The largest guaranteed minimum timeout is
  4096 × 256 at the fastest LSI: ≈ 17.5 s on V203x6/x8 (60 kHz) and ≈ 23.3 s on V203RB (45 kHz);
  the parts whose datasheet is not read use the V203x6/x8 bounds. A longer `at_least` request is
  `OutOfRange`.
- A second `iwdg.start` or `wwdg.start` returns `Busy` (one owner, Invariants): neither watchdog
  can be stopped once running, so the claim lasts until reset.
- `start` waits for `PVU`/`RVU` to clear (at most 5 LSI cycles, RM §7.3.4; 200 µs at 25 kHz) under
  an internal deadline and reads both back, though the RM says waiting is optional.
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

The counter keeps falling between `feed`'s read and its write; `feed` masks interrupts around the
pair and checks that one WWDG tick (4096 × 2^WDGTB / PCLK1) exceeds the pair's cycle count, so the
counter cannot cross from "too early" to "allowed" or from 0x40 to 0x3F between them unnoticed.

## RTC, backup registers and power

### API sketch

```zig
pub const Source = union(enum) {
    lse, lsi,
    hse: struct { divider: ?enum { div128, div512 } = null }, // required where the divider is not known
};
pub const Error = error{ Timeout, SourceLocked, OscillatorNotReady, OutOfRange, LotDependent,
                         Busy };
pub const Rtc = struct {
    pub fn init(cfg: struct { source: Source, prescaler: ?u20 = null },
                timeout) Error!Rtc;                             // claims (Busy); keeps a running RTC
    pub fn counter(self) Error!u32;                             // waits RSF if unsynced; double read
    pub fn resync(self) Error!void;                             // clear RSF, wait for it; after stop-mode wake
    pub fn set_counter(self, value: u32, timeout) Error!void;   // config mode
    pub fn set_alarm(self, value: u32, timeout) Error!void;
    pub fn take_flags(self) packed struct { second, alarm, overflow: bool };
    pub fn deinit(self) void;                                   // releases the claim; the RTC keeps running
};
pub const backup = struct {
    pub const count: comptime_int;          // 10 or 42 per variant
    pub fn read(index: u6) u16;             // index 1..count = BKP_DATAR1..DATARcount
    pub fn write(index: u6, value: u16) error{TamperLatched}!void;
    pub fn configure_tamper(cfg: ?struct { active_high: bool }) void;
    pub fn take_tamper() bool;              // TEF, cleared through CTE
};
pub const power = struct { pub fn enable_backup_access() void; };   // PWR_CTLR.DBP
```

### Rules

- Access: `PWREN` and `BKPEN` in `RCC_APB1PCENR`, then `PWR_CTLR.DBP` (RM §4.2, §2.4.1 bit 8).
- `RTCSEL` cannot change once `RTCEN` is set, until a backup-domain reset (RM §3.4.9). `init` on a
  running RTC with the same source keeps it (the counter survives system reset, RM §6.2.2); with a
  different source it returns `SourceLocked` and never issues `BDRST` itself, because `BDRST`
  also clears the backup data registers. The SDK's RTC example calls `BKP_DeInit` unconditionally.
- HSE divider: on V20x_D6 RM §3.4.9 makes it /512 or /128 by lot, and on V20x_D6 and V20x_D8
  DS V2.7 §2.5.12 says /128 where the RM says /512 (D8) or lot-dependent (D6). On those two
  variants `init` with `.hse` and no `divider` returns `LotDependent`; a caller who passes the
  divider gets it used for the prescaler, and a wrong guess runs the RTC 4× fast or slow. On D8W
  (/512) and V30x (/128) the RM's divider is used.
- `init` starts the source and waits for it under the caller's deadline: LSI (`LSION`, `LSIRDY`,
  RM §3.4.10; 100 µs typical start-up, DS V2.7 Table 4-14) or LSE (`LSEON`, `LSERDY`; 800 ms
  typical start-up, DS V2.7 Table 4-12). A source not ready by the deadline is
  `OscillatorNotReady`. The default prescaler gives 1 Hz at the typical LSI: 39 kHz on V203x6/x8,
  32 kHz on V203RB (DS V2.7 Table 4-14), 40 kHz (RM §3.4.10) elsewhere.
- Reads wait for `RSF` after reset, wake or APB1 clock stop (RM §6.2.3, §6.3.2). A system reset
  clears `RSF` (`RTC_CTLRL` resets to 0x0020, RM §6.3 Table 6-1), and a standby wake resets the
  microcontroller (RM §2.3). After a stop-mode wake or an APB1 clock stop the hardware leaves `RSF`
  set, and RM §6.3.2 asks software to clear it first; the driver cannot see the wake. So: `init`
  clears `RSF` (`RTC_CTLRL` mask, Invariants) and waits for it; `resync` does the same and must be
  called by firmware after every stop-mode wake and after re-enabling the APB1 clock, before the
  next `counter` or `set_*`; `counter` waits for `RSF` if it is clear. A `counter` after a stop wake
  without `resync` can return a stale value.
- The `RSF` waits (`init`, `resync`, `counter`) have an internal deadline of 3 RTCCLK periods at
  the configured source's slowest clock, computed by `init` (Invariants, clock-derived deadlines):
  LSI at its 25 kHz minimum (DS V2.7 Table 4-14): 120 µs; LSE at 32.768 kHz nominal with the 4×
  margin: 366 µs; HSE at the board's `hse_frequency` divided by 512 whatever divider the caller
  passed (so a wrong guess cannot shorten it), with the 4× margin: 768 µs at 8 MHz, 2.05 ms at the
  3 MHz minimum HSE (DS V2.7 features list, 3-25 MHz). They return `Timeout`, so a stopped RTCCLK
  (an LSE failure) does not hang `counter`.
- Writes to `PSCR`, `CNT`, `ALRM` follow RM §6.2.3: wait `RTOFF`, set `CNF`, write, clear `CNF`,
  wait `RTOFF`, all under one deadline. The SDK's `RTC_SetCounter`/`RTC_SetAlarm` skip the leading
  `RTOFF` wait. `set_alarm` clears `ALRF` before it writes `ALRM`.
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
| `stale` | APB1 view may be stale, `RSF` still 1 | stop-mode wake, APB1 clock stop (the hardware does not clear `RSF`, RM §6.3.2) | `resync` (→ `unsynced`) | foreground (must call `resync`) |
| `ready` | counting, RTOFF=1 | sync, end of a write | `set_*`, stop-mode entry | foreground |
| `config` | counting, CNF=1, shadow writes | `CNF=1` | `CNF=0` | foreground |
| `committing` | copying to backup domain, RTOFF=0 | `CNF=0` | `RTOFF=1` | hardware |

| Event | `ready` | `config` | `committing` | Cleared |
| --- | --- | --- | --- | --- |
| SECF/OWF | latched, reported by `take_flags` | latched | latched | by `take_flags`, `RTC_CTLRL` mask |
| ALRF | latched, reported by `take_flags` | latched | latched | by `take_flags`; by `set_alarm` before it writes `ALRM` |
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
| LSI start-up | 100 µs typical | DS V2.7 Table 4-14 | caller's `init` deadline |
| LSE start-up | 800 ms typical | DS V2.7 Table 4-12 | caller's `init` deadline |
| write completion, RSF | one RTCCLK edge after `CNF=0`; sync on an RTCCLK edge | RM §6.2.3 (no number) | `RSF` deadline: 3 RTCCLK periods of the configured source (Rules: 120 µs LSI, 366 µs LSE, 768 µs to 2.05 ms HSE); `RTOFF` waits under the caller's deadline |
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
                         InvalidFilter, InvalidDlc, NotStarted };
pub const ErrorState = enum { active, warning, passive, bus_off };

pub fn Instance(comptime controller: enum { can1, can2 }) type {
    fn init(self: *@This(), config: Config, filters: []const Filter,
            rx_ring: []Frame) Error!void;                    // claims: Busy
    fn transmit(self, frame: Frame) Error!TxTicket;          // claims a free mailbox
    fn poll_transmit(self, ticket: TxTicket) ?TxResult;      // ok, arbitration_lost, error, aborted
    fn abort(self, ticket: TxTicket) void;
    fn receive(self) Error!?Frame;                           // ring; RxOverrun once, then frames
    fn error_state(self) ErrorState; fn error_counters(self) struct { tec: u8, rec: u8, lec: u3 };
    fn recover(self, timeout) Error!void;                    // INRQ cycle after bus-off, ABOM=0
    fn sleep(self, timeout) Error!void; fn wake(self, timeout) Error!void;
    fn deinit(self, timeout) Error!void;                     // releases the claim
};
```

`init` waits for `INAK`/`SLAK` under an internal deadline from the Timing budget and has `Timeout`
in its error set; the other waits take the caller's deadline.

The names follow `port/espressif/esp/src/hal/twai.zig` (`Frame`, `Identifier`, `Timing`,
`Filter`). There is no `drivers/src/base` CAN interface yet; one follows when a second port needs
it.

### Rules

- CAN leaves reset in sleep mode (RM §24.2.1). `init`: clear `SLEEP`, set `INRQ`, wait `INAK=1`
  and `SLAK=0`; write `BTIMR` (including `SILM`/`LBKM`, init mode only, RM §24.3, §24.7); clear
  every latched flag (`TSTATR` per mailbox, `RFIFOx` `FULL`/`FOVR`, `STATR` `ERRI`/`WKUI`/`SLAKI`,
  `ERRSR` `LEC` = 111b) before enabling interrupts; set filters; clear `INRQ`, wait `INAK=0`. Every
  wait has a deadline (Timing budget); the SDK bounds them by `0xFFFF` loop counts and `CAN_Sleep`
  checks `SLAK` once.
- `CAN_CTLR.DBF` (b16) resets to 1: during a debug halt the transceiver is disabled while the FIFOs
  stay readable (RM §24.7.1). `init` keeps it unless `run_in_debug` is set; `CAN1_STOP`/`CAN2_STOP`
  in `DBGMCU_CR` (RM §34.2.1) are separate.
- Registers are accessed as 32-bit words (RM §24.7).
- Bit timing: Tq = (BRP+1) × tPCLK1, bit = (TS1+1) + (TS2+1) + 1 Tq, rate ≤ 1 Mbit/s
  (RM §24.7.8, §24.1). RM §24.5.8 omits the +1 on BRP in its prose; the register section is followed.
- Filters: 28 banks; bank registers change only with `FCTLR.FINIT=1`, which stops reception while
  set (RM §24.2.1, §24.7.19). On V30x with CAN2, banks from `CAN2SB` (reset 14) belong to CAN2
  (RM §24.7.19). `init` with no filters installs one accept-all mask bank to FIFO0.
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
  sets `ABRQx`; the result is read from `TXOKx` (RM §24.5.3).
- Receive: two FIFOs of three; read `RXMIR`/`RXMDTR`/`RXMDLR`/`RXMDHR`, then `RFOM` releases the
  slot (RM §24.5.5). `FULLx` and `FOVRx` are RW1Z beside `RFOMx` (RM §24.7.4); they are cleared with
  the `RFIFOx` mask so the clear never releases a frame. `RFLM=1` (`discard_new`) drops the new frame
  on overflow, `RFLM=0` (`overwrite_last`) overwrites the last stored one (RM §24.7.1).
- Errors: active below 128, passive above 127, bus-off above 255 TEC (RM §24.5.7). Recovery needs
  128 occurrences of 11 consecutive recessive bits (RM §24.5.7, §24.7.1 `ABOM`), automatically
  with `ABOM=1`, else by an `INRQ` cycle. On a loaded bus each occurrence is one frame's end of
  frame and intermission, so recovery can take 128 longest frames (Timing budget).
- `recover` (ABOM=0, `bus_off`): aborts every queued mailbox (`ABRQx`) and waits for its `RQCPx`,
  so each ticket ends as done(ok) or done(aborted) on a cited path (RM §24.5.3) instead of on the
  unsourced behaviour of entering init; then masks this controller's vectors in the PFIC, sets
  `INRQ`, waits `INAK=1`, runs the reconcile, clears `INRQ`, unmasks, and waits under the caller's
  deadline for `INAK=0` and then `BOFF=0`. If `BOFF` is still set at the deadline it returns
  `Timeout` and the phase stays `bus_off` (the hardware keeps counting towards recovery); a later
  `recover` while `BOFF` is set and `INRQ` already cycled only waits again.
- `receive` returns `RxOverrun` once when frames were lost since the last call (`rx_overrun`
  non-zero, cleared by that call), and frames from the ring on the following calls; `null` means
  the ring is empty. The frames already in the ring are not dropped by the report.
- `LEC` is `ERRSR[6:4]`, RW (RM §24.7.7). After storing a code the ISR writes 111b, which the RM
  reserves for software so that the next hardware update is visible.
- Debug freeze: `CAN1_STOP` b20, `CAN2_STOP` b21 (RM §34.2.1).
- Pins: CAN1 on PA11/PA12, PB8/PB9 or PD0/PD1 (`CAN1_RM`, RM §10.2.11 Table 10-35); CAN2 on
  PB12/PB13 or PB5/PB6 (Table 10-36). Silent loopback needs no pins: the driver leaves the GPIO
  alone in that mode, so on the QT Py (PA11/PA12 are USB, PB8 is the BOOT0 button) the self-test
  does not touch them.
- Time-triggered mode (`TTCTLR`/`TTCNT`) is out of scope; those registers are missing from the SVDs.

### Coexistence with USB (V20x and V30x)

- **Packet memory.** With CAN in use, USBD owns the low 384 B of the shared 512 B SRAM and the CAN
  filters the high 128 B; with CAN1 and CAN2 both in use, USBD owns the low 256 B and the filters
  the high 256 B (RM §21.2.2). `usbd.zig` today allocates up to the full 512 B (`Pma.size = 512`,
  checked only by `assert` in `pma_alloc`). PR3 makes the limit a comptime value: 384 B when the
  firmware uses CAN1 only, 256 B when it uses CAN2, and 256 B on the variants where the SDK copy
  above runs; the limit is checked at comptime from the endpoint configuration, not by `assert`.
- **BTABLE sizing (PR3 prerequisite).** `usbd.zig` reserves a fixed 64 B buffer description table
  (`Btable.size`, `pma_next = Btable.size`). With CDC that totals 272 B (BTABLE 64, EP0 64, CDC
  notification 16, bulk OUT 64, bulk IN 64), over the 256 B limit of the QT Py (V20x_D6, SDK copy).
  PR3 sizes the BTABLE to 8 B × (highest endpoint number in use + 1), since an endpoint's entry
  sits at offset 8 × its number (`usbd.zig:Btable`). CDC's endpoint numbers come from
  `core/src/core/usb.zig:next_ep`: EP0 and 1..2 without `unique_endpoints` (BTABLE 24 B, CDC total
  232 B), EP0 and 1..3 with it (BTABLE 32 B, total 240 B). The comptime check above stays and fails
  a configuration that still does not fit.
- **Shared vectors.** IRQ 35 is USB_HP or CAN1_TX, IRQ 36 USB_LP or CAN1_RX0 (RM §9.3 Table 9-2;
  `qingkev4-rv32imac.zig: USB_HP_CAN1_TX`, `USB_LP_CAN1_RX0`). `irq_share.zig` supplies both as
  `hal.default_interrupts` entries, so an application handler on them is a compile error as for
  TIM2 (`cpus/main.zig:generate_vector_table`, `overwrite_hal_interrupts`). Each handler calls
  every registered service; a service is a pointer set by `can.Instance.init` (and, if USBD gets an
  interrupt mode, by `usbd`), null otherwise, so an image without CAN links only the handler and
  two null pointers. `CAN1_RX1` (37) and `CAN1_SCE` (38) are CAN-only; `can.zig` supplies them, and
  on V30x D8C `CAN2_TX`, `CAN2_RX0`, `CAN2_RX1`, `CAN2_SCE` (79-82, `qingkev4-rv32imacf.zig`), as
  default handlers calling the same per-controller service pointer. On chips without CAN2 those
  four entries are absent. Masking a controller's vectors in the PFIC during the reconcile also
  masks USB on 35/36, which is harmless while USBD is polled.
- **No interrupt storm from polled USB.** `usbd.zig` is polled (`poll`'s `in_isr` is ignored) but
  sets `CNTR.RESETM` and `CNTR.CTRM`. Once CAN enables IRQ 35/36 in the PFIC, a USB event would
  raise the shared line with no USB service to clear it. PR3 clears USBD's interrupt masks in polled
  mode. That ISTR flags still latch with the masks clear (as on the STM32F103 USB block) is not
  stated in RM §21.3.2; the coexistence self-test checks it (enumeration and CDC traffic with the
  masks clear).

### Design tables: CAN

Phases:

| Phase | Hardware doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `sleep` | clock stopped (reset state) | reset, `sleep` | `init`, `wake`, bus wake-up (`AWUM`) | foreground; hardware with `AWUM` |
| `init` | off the bus, INAK=1 | `init`, `recover`, `deinit` | `INRQ=0` and INAK=0 | foreground |
| `active` | on the bus, error active or warning | leaving `init` | counters > 127, bus-off, `sleep`, `deinit` | hardware (error state), foreground (calls) |
| `passive` | on the bus, passive error flags only | counters > 127 | counters < 128, bus-off | hardware; ISR records it |
| `bus_off` | off the bus | TEC > 255 | 128 occurrences of 11 recessive bits with ABOM=1 (hardware), or `recover` then the same count | hardware, or foreground via `recover` |

Ownership:

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `tx_slot[0..3]` state (free, queued, done + result) | foreground (claim, release, reconcile), ISR (done) | both | critical section on claim; ISR writes only `queued → done` |
| `tx_slot[i].ticket` sequence | foreground | foreground | single writer; tells a ticket from an earlier use of the slot |
| `rx_ring` head | ISR, reconcile | foreground | single producer (the reconcile runs with the controller's vectors masked), indices only |
| `rx_ring` tail | foreground | ISR | same |
| `rx_overrun` count | ISR | foreground (`receive` clears it) | critical section on clear |
| `CAN_INTENR.FMPIEx` | ISR (clears it when the ring is full), foreground (`receive` sets it after freeing a slot; `init` writes the whole register before the vectors are enabled) | hardware | read-modify-write on both sides, no lock. Lost update, benign: if the ISR's clear lands inside `receive`'s read-modify-write, `receive` writes `FMPIE=1` back; the ISR then fires again, finds the ring full or drains into the freed slot, and clears it again. The cost is one extra interrupt |
| `claimed` | `init` (set), `deinit` (clear) | `init` | critical section |
| `error_state`, `lec` | ISR (SCE) | foreground | single writer, word-sized |
| requested `Config` | foreground | foreground | never reused for current hardware state |

Events × phases:

| Event (enable) | `sleep` | `init` | `active` | `passive` | `bus_off` | Cleared |
| --- | --- | --- | --- | --- | --- | --- |
| `RQCPx` (TMEIE) | impossible | possible: completed or aborted before INAK=1; reported by the reconcile | record TXOK/ALST/TERR into the slot, mark done | same | aborted by `recover` | `TSTATR` mask for mailbox x (all four flags), in the ISR or reconcile after recording; before the slot is reused |
| `FMPx > 0` (FMPIEx) | impossible | possible: received before INAK=1; drained by the reconcile | drain FIFO into ring, `RFOM` each | same | impossible | `RFOM` per frame |
| `FULLx` (FFIEx) | impossible | possible: latched before INAK=1; reconcile | drain (same handler) | same | impossible | `RFIFOx` mask after draining |
| `FOVRx` (FOVIEx) | impossible | possible: latched before INAK=1; reconcile | count overrun, drain | same | impossible | `RFIFOx` mask after counting |
| ring full when a frame arrives | n/a | n/a | leave the frame in the FIFO, mask FMPIE until `receive` frees space | same | n/a | `receive` re-enables FMPIE |
| `EWGF`/`EPVF`/`BOFF` (EWGIE/EPVIE/BOFIE + ERRIE) | impossible | impossible | update `error_state` | same | update; with ABOM=0 stay until `recover` | `ERRI` with the `STATR` mask; state bits are status |
| `LEC` 1..6 (LECIE) | impossible | impossible | store `lec` | same | store | write 111b after storing (RM §24.7.7) |
| `WKUI` (WKUIE) | bus activity | impossible | impossible | impossible | impossible | `STATR` mask; cleared by `sleep` before it sets `SLEEP` |
| `SLAKI` (SLKIE) | entered sleep | impossible | impossible | impossible | impossible | `STATR` mask; cleared by `sleep` before it sets `SLEEP` |
| frame or transmission completed between the `INRQ` request and INAK=1 | n/a | reconcile: with this controller's vectors masked, after INAK=1 (no further bus activity), the ISR body runs once, so every done mailbox and stored frame is reported | n/a | n/a | n/a | by the reconcile |

`INRQ` takes effect "after the current activity is completed" (RM §24.7.1), so the reconcile runs
after `INAK=1`, not before `INRQ`. `deinit` aborts queued mailboxes and waits for their `RQCPx` under
its deadline before it sets `INRQ`, as `recover` does.

Entry points × phases:

| Call | `sleep` | `init` | `active` | `passive` | `bus_off` |
| --- | --- | --- | --- | --- | --- |
| `init` | run, or `Busy` if claimed | `Busy` | `Busy` | `Busy` | `Busy` |
| `transmit` | `NotStarted` | `NotStarted` | run, or `NoMailbox` | run (hardware may delay) | `BusOff` |
| `poll_transmit`, `abort` | run (slots aborted) | run | run | run | run |
| `receive` | run (ring only) | run (ring only) | run | run | run (ring only) |
| `error_state`, `error_counters` | run | run | run | run | run |
| `recover` | `NotStarted` | run (no-op) | run (no-op) | run (no-op) | first call: abort mailboxes, INRQ cycle, reconcile, wait INAK=0 then BOFF=0; a later call while BOFF is set and the INRQ cycle is done only waits for BOFF=0 again; `Timeout` while BOFF stays set |
| `sleep` | run (no-op) | run | run: waits for queued mailboxes or aborts them on deadline | same | run |
| `wake` | run | run (no-op) | run (no-op) | run (no-op) | run (no-op) |
| `deinit` | run | run | run (abort mailboxes, INRQ, reconcile, sleep) | same | same |

Timing budget:

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| bit rate | ≤ 1 Mbit/s | RM §24.1 | `Timing.init` |
| TS1, TS2, SJW, BRP ranges | 1-16, 1-8, 1-4 Tq; 1-1024 | RM §24.7.8 | `Timing.init` |
| receive FIFO depth | 3 per FIFO | RM §24.5.5 | ISR drain deadline |
| shortest frame | 44 bits + 3 bits intermission (standard ID, no data) | CAN 2.0 Part A, Data Frame and Interframe Space | ISR latency: 3 frames ≈ 141 µs at 1 Mbit/s from the first FMP until a fourth frame overflows the FIFO |
| longest frame | extended ID, 8 data bytes, worst-case stuffing (about 160 bits) | CAN 2.0 Part B, Data Frame and Bit Stuffing | INAK/SLAK deadlines: 2 longest frames + 11 bits at the configured rate, at least 1 ms |
| bus-off recovery | 128 × 11 recessive bits on an idle bus; up to 128 longest frames (128 × 160 bits: 164 ms at 125 kbit/s, 20.5 ms at 1 Mbit/s) on a loaded bus | RM §24.5.7, §24.7.1 `ABOM` | minimum useful `recover` deadline |
| INAK/SLAK response | no figure in the RM | open | deadlines above |

Spec rules (host tests are pure functions over `Timing`, `Filter`, and frame packing):

| Clause | Rule | Host test |
| --- | --- | --- |
| CAN 2.0 Part A/B, Data Frame | Standard ID 11 bits, extended 29 bits; the `Identifier` union makes other widths unrepresentable | `can: identifier pack round trip` |
| ISO 11898-1:2015, DLC coding | Transmit DLC 0-8; DLC 9-15 on receive means 8 data bytes, `dlc` keeps the raw value | `can: dlc above 8 reads 8 bytes` |
| CAN 2.0 Part A, Remote Frame | A remote frame carries no data; its DLC is the requested length | `can: remote frame packs no data` |
| CAN 2.0 Part B, Bit Timing Requirements | 8 to 25 Tq per bit; SJW ≤ min(4, phase segment 1); phase segment 2 ≥ information processing time (2 Tq). TS1 here holds propagation and phase segment 1, so the driver also keeps SJW ≤ TS2 | `can: timing rejects out-of-range segments` |
| CAN 2.0 Part B, Bit Timing Requirements | `Timing.init` hits the requested rate exactly and the sample point within one Tq, else compile error | `can: timing exact for 125k..1M at 36/72 MHz PCLK1` |
| CAN 2.0 Part B, Fault Confinement | passive at TEC or REC > 127, bus-off at TEC > 255 (matches RM §24.5.7) | `can: error state from counters` |
| RM §24.5.6 | 16-bit filters carry STID, RTR, IDE, EXID[17:15]; 32-bit carry STID, EXID, IDE, RTR | `can: filter bit layout` |
| RM §24.5.2 | With `TXFP=0` the lower ID wins, then the lower mailbox | `can: mailbox priority model` |
| RM §24.7.3, §24.7.4 | The `TSTATR` clear mask for mailbox x sets its four flags and no `ABRQ`; the `RFIFOx` clear mask never sets `RFOM` | `can: flag clear masks` |

## QT Py CH32V203 bench plan

Adafruit QT Py CH32V203 (CH32V203G6U6): no HSE, no LSE, USB on PA11/PA12, BOOT0 button on PB8
(Adafruit's Eagle schematic). Every self-test reports over USB CDC and needs no wiring.

| Self-test | What it checks |
| --- | --- |
| `selftest_adc` | Vrefint inside 1.17-1.23 V (DS V2.7 Table 4-5) and temperature within ±12 °C (DS V2.7 Table 4-30) of an ambient passed at build time, by single read and by DMA scan (internal channels in the scan sequence), with `sdk_offset` on and off; DMA scan equals single reads; a continuous ring advances, and `latest` reports `Overrun` when the copy is delayed by one half pass and by several whole laps; the `TSVREFE` settle time, measured as back-to-back Vrefint reads against SysTick from `TSVREFE` 0→1 |
| `selftest_timer` | TIM1 PWM (MOE set, no pin) as master with `TRGO = oc1ref`; TIM3 slave on ITR0 (TIM1) in reset mode captures the period through TRC (duty is not checked: capture polarity on TRC is not documented); capture by DMA; burst DMA rewrites TIM1 `ATRLR`, `RPTCR` and `CH1CVR` (three registers: `RPTCR` sits between the other two, written with its current value) and the captured period follows; a `capture_dma` whose timeout passes before `out` fills leaves the stack bytes after `out` untouched by later edges |
| `selftest_flash` | last page and last block in range: erase reads `erased_word`, program 256 B, read back, erase again, check `erased_word`; `WriteProtected` and `OutOfRange` paths; the image's own pages refused; `erase_page` and `erase_block` timed against SysTick (the figures for the block-erase assumption); the ISR fetch stall: TIM3 and TIM4 update interrupts at a known rate, the TIM3 handler in R0WAIT and the TIM4 handler in a linker section placed beyond R0WAIT (past the QT Py's 32 KB), each counting during a page erase and a block erase against SysTick |
| `selftest_watchdog` | IWDG timeout and WWDG late and early feeds each reset the board; the next boot reports `iwdg`/`wwdg` in `reset_cause`; `TooEarly` and `OutOfRange` returned without a reset |
| `selftest_rtc` | RTC on LSI counts against SysTick within the LSI bounds (DS V2.7 Table 4-14); alarm flag; counter and backup registers survive a software reset; `resync` clears `RSF` and sees it set again within its deadline; `SourceLocked` on a different source; `LotDependent` for `.hse` without a divider; `Busy` on a second `init` |
| `selftest_can` | silent loopback at 1 Mbit/s and 125 kbit/s: frames of every DLC, standard and extended, remote; filters route to FIFO0/FIFO1 and drop non-matching IDs; FIFO overflow counted; all beside a running USB CDC (shared vectors and packet memory, BTABLE sized by PR3) |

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
  reused for ADC and timer DMA. PR #188 (open) widens `Channel` to `enum(u4)` with
  `Dma2Ch1`..`Dma2Ch7` for V30x; these PRs rebase on it if it merges first and use DMA2 for
  TIM5-10 only then.
- `port/wch/ch32v/src/hals/time.zig`: TIM2 boot clock; PR #188 adds `time.PolledClock` (SysTick),
  used here for interrupt-free deadlines, read only (Invariants).
- `port/wch/ch32v/src/hals/usbd.zig`: the packet-memory allocator and fixed BTABLE that PR3 sizes.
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

Nothing is built yet. Each invariant is to be protected by the host tests named in the CAN spec
table and by the self-tests in the bench plan, run on the QT Py CH32V203. `temperature_c` gets a
host test against the SDK's integer formula (`adc: temperature falls as voltage rises`), since the
bench's ±12 °C window cannot tell a sign error near the reference temperature. V30x builds are
compile-only until a bench board runs them; a PR that ships them says so.

## Open questions

- PR split (decided): PR1 ADC and timers; PR2 flash, IWDG/WWDG, RTC/BKP/PWR and reset cause; PR3
  CAN with the USBD packet-memory limit, BTABLE sizing, the shared-vector handlers and the USBD
  interrupt-mask change.
- Should the SDK's ADC calibration offset be on by default, given that the RM does not document it?
- The `TSVREFE` setup time has no figure in the RM or DS V2.7; `internal_settle_us` comes from the
  `selftest_adc` measurement.
- Whether instruction fetches stall while flash BSY is set, inside and beyond R0WAIT, and how long
  a 32 KB `BER32` erase takes, decide the `erase_block` TIM2 rule and its deadline; the
  `selftest_flash` measurements answer them.
- CH32V103: a time base first (the V103 HAL starts no clock today, and its SVD models no SysTick
  counter), then these drivers for the V103. Not part of #189's PRs.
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
