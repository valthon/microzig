# ESP32-P4 bring-up (phase 1)

Covers: port/espressif/esp/build.zig, port/espressif/esp/patches/esp32_p4.zon, port/espressif/esp/ld/esp32_p4/, port/espressif/esp/src/cpus/esp_riscv/esp32_p4.zig, port/espressif/esp/src/hal.zig, port/espressif/esp/src/hal/compatibility.zig, port/espressif/esp/src/hal/cache.zig, port/espressif/esp/src/hal/clocks/hp_sys_clkrst.zig, port/espressif/esp/src/hal/clocks/esp32_p4.zig, port/espressif/esp/src/hal/system/esp32_p4.zig, port/espressif/esp/src/hal/ldo.zig, port/espressif/esp/src/boards/esp32_p4_function_ev_board.zig, tools/esp-image/src/, examples/espressif/esp/src/selftest_p4.zig

Status: core bring-up implementation. Bench qualification is pending. The core reuses the
CLIC layer and HP_SYS_CLKRST clock code introduced by PR #200.

## Purpose

Bring up ESP32-P4 HP core 0 as a MicroZig target with two peripherals that show that the portable
storage and network layers added with the CH32V307 are not CH32V307-shaped:

- the SD card on the P4 SD/MMC host: [ESP32-P4 SD card](esp32-p4-sd-card.md)
- Ethernet on the P4 EMAC with an external RMII PHY: [ESP32-P4 Ethernet](esp32-p4-ethernet.md)

Phase 1 delivers an app image booted by the IDF second-stage bootloader, a clock tree that reads back
what it set, SYSTIMER, GPIO and IO MUX, the USB Serial/JTAG logger, eFuse MAC and revision, L1 cache
maintenance, the VO4 LDO, the ESP32-P4-Function-EV-Board, and a no-wiring `selftest_p4`. The SD and
Ethernet drivers follow separately. Every unported HAL module fails at compile time with "not ported
to ESP32-P4". Core 1, PSRAM, the RTOS, the camera and display paths, USB OTG and the LP core are out
of scope.

Sources:
- **IDF**: ESP-IDF v6.1.1, the latest release (paths relative to `components/`).
- **TRM**: ESP32-P4 Technical Reference Manual v1.0.
- **DS**: ESP32-P4 Series Datasheet pre-release v0.7 (covers chip revision v3.x only).
- **Errata**: ESP32-P4 Series SoC Errata v1.6.
- **Guide**: ESP32-P4 Chip Revision v3.x User Guide v1.1.
- **Board**: ESP32-P4-Function-EV-Board schematic v1.5.2 and the esp-dev-kits user guides for that board and the
  ESP32-P4X-Function-EV-Board.

## Decisions

| Topic | Pick and reason |
| --- | --- |
| Chip revision | v3.x first, v1.x selected at build time with `-Dp4_revision=v1`. IDF builds the two separately: v3.x "is not compatible with 0.x and 1.x" (`esp_hw_support/port/esp32p4/Kconfig.hw_support:1-11`). The board in hand may carry either: the v1.5.2 board guide does not name the revision, and the P4X board carries v3.1 or later. The revision is the first bench reading: in eFuse `RD_MAC_SYS_2`, major = bit 23 above bits 5:4 and minor = bits 3:0 (Errata, chip identification; IDF `hal/esp32p4/include/hal/efuse_ll.h:83`, `efuse/esp32p4/esp_efuse_table.csv:237-247`); the other revision is built and kept compiling, and is marked built-only until a board runs it. |
| What the revision changes | App RAM layout, bootloader `iram_loader_seg` start, ROM symbol set, the CLIC threshold access, the CPU ceiling and the Zb extensions (Guide §1.1, §1.5). Table [Revision deltas](#revision-deltas). Peripheral register layouts for EMAC are identical between IDF's `hw_ver1` and `hw_ver3` headers; SD/MMC differs only in how fields are grouped (`soc/esp32p4/register/hw_ver{1,3}/soc/sdmmc_struct.h`). |
| SVD | esp-pacs `esp32p4` SVD, byte-identical, provenance in the port README, with a `patches/esp32_p4.zon` for anything missing, as the S31 does. Which revision the SVD describes is checked against IDF's `hw_ver3` headers before use. |
| CPU features | `m,a,f,c,zicsr,zifencei` for both revisions, plus `b` (Zba, Zbb, Zbs) on v3: IDF builds v3 with `rv32imafcb` and v1 with `rv32imafc` (`soc/project_include.cmake:17-22`; Guide §1.1). Zcb stays out: no source splits it by revision and IDF does not enable it. Zcmp stays out, as on the S31: IDF sets `SOC_CPU_ZCMP_WORKAROUND`, `SOC_CPU_ZCMP_PUSH_REVERSED` and `SOC_CPU_ZCMP_POPRET_ISSUE` (`soc/esp32p4/include/soc/soc_caps.h:191-222`). The PIE and hardware-loop extensions are not used. |
| Float ABI | `ilp32f`, as on the S31, so IDF blobs can link later. The FP save rule of [esp-clic.md](esp-clic.md) applies; IDF flags the same `SOC_CPU_HAS_FPU_EXT_ILL_BUG`. |
| Boot | App image in the factory application partition (0x10000 in IDF's single-app layout) behind the IDF second-stage bootloader at flash offset 0x2000 (`esp_rom/esp32p4/Kconfig.soc_caps.in:94-96`). Image chip id 0x0012 (`bootloader_support/include/esp_app_format.h:27`). Minimum and maximum chip revision 300 and 399 for v3, 0 and 199 for v1 (`Kconfig.hw_support:13-45, 66-69`). IDF's v3 default minimum is 301; MicroZig uses IDF's `ESP32P4_REV_MIN_300` option so a v3.0 chip also runs, with the v3.0 erratum in [LDO](#ldo). The bootloader already on the board is used as is; the first bench step reads its header. |
| Default CPU clock | 400 MHz on v3, 360 MHz on v1 (IDF app defaults, `esp_system/port/soc/esp32p4/Kconfig.cpu:1-23`). The bootloader hands over at 100 MHz on v3 and 90 MHz on v1 (`bootloader/Kconfig.projbuild:39-43`). |
| CPU module | `esp_riscv.zig` stays the one CPU module, with the CLIC path of [esp-clic.md](esp-clic.md) and its [P4 deltas](esp-clic.md#p4-deltas). |
| Internal RAM and cache | Internal L2MEM is reached by the CPU through the L1 data cache (`SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE`, `soc_caps.h:189`; TRM §9.3.3.2), and DMA bypasses it. This is the property the CH32V307 never had, so every DMA buffer rule in the SD and Ethernet docs comes from it. [Cache](#cache) below. |
| Peripheral interrupts | None in phase 1. Both drivers poll from the foreground, as the portable SD and network contracts require; the logger keeps its interrupt. |

## Revision deltas

| Item | v3.x | v1.x | Source |
| --- | --- | --- | --- |
| App RAM | `0x4FF00000 + L2 cache size` to `0x4FFADFC0` | `0x4FF00000`–`0x4FF2BBD0`, then `0x4FF40000` for `0x80000 − L2 cache size` bytes | `esp_system/ld/esp32p4/memory.ld.in:19-41, 83-88`; Guide §1.5 |
| bootloader `iram_loader_seg` | from `0x4FFADFC0` | from `0x4FF2BBD0` | `bootloader/subproject/main/ld/esp32p4/bootloader.memory.ld.in:27-30, 56-59` |
| CLIC threshold | `mintthresh` CSR | MMIO `CLIC_INT_THRESH_REG` written with `MIE` clear; `mintstatus` CSR 0x346 | [esp-clic.md](esp-clic.md#p4-deltas) |
| CPU ceiling | 400 MHz (CPLL 400) | 360 MHz (CPLL 360) | `Kconfig.cpu:1-23`; Guide §1.1 |
| CPU / MEM / APB rates | 400/200/100, 200/200/100, 100/100/100 MHz | 360/180/90, 180/180/90, 90/90/90 MHz | `rtc_clk.c:225-283` |
| Zb | yes | no | Guide §1.1; `soc/project_include.cmake:17-22` |
| interrupt sources | includes 133–135 (DMA2D IN CH2, OUT CH3, AXI perf monitor) | not present | `soc/esp32p4/include/soc/interrupts.h:154-160` |
| ROM symbols | default set | `esp32p4.rom.eco0_4*.ld` | `esp_rom/CMakeLists.txt:88-89` |

The linker uses IDF's default 128 KiB L2 cache layout (`esp_system/port/soc/esp32p4/Kconfig.cache:3-45`).
Startup sets this size itself and then checks the resulting register. On v1 the default sections use the lower RAM bank
and the linker exposes the upper bank as `DRAM_HIGH` for explicitly placed sections.

Direct `esp-image` conversion requires the complete revision pair for the
ELF's silicon family. In program-header mode the linker can include 32
leading zero bytes in the first load segment. Packaging drops that prefix
so the application descriptor occupies image byte 32 and the mapped
address agrees with the bootloader's flash MMU alignment.

### Flash segment contract

IDF v5.4, v5.5.1 and v6.1.1 `bootloader_support/src/bootloader_utility.c`,
`unpack_load_app`, require exactly two mapped segments on shared D/I-window
chips (P4, C6, H2 and S31). C3 has separate windows and retains only the last
segment per window. `esp-image` rejects any layout exceeding those mapping
slots, and rejects fewer than two mappings on shared-window chips.
The C3/C6 flashless targets explicitly select `ram_only` conversion for the
ROM loader; that format requires zero flash mappings and preserves their
existing RAM-only image bytes.

The descriptor and constants form one contiguous mapped segment, with text on
the next 64-KiB page. Following IDF v6.1.1 `esp_system/ld/ld.flash.sections`
and v5.5.1 `esp_system/ld/esp32p4/sections.ld.in`, the descriptor output section
ends at `ALIGN(ALIGNOF(.flash.rodata))`. A fixed 16-byte end alignment leaves
a gap when constants require 64-byte alignment, producing three mappings in
section-header conversion. P4 and S31 had this same defect; C6 already used
the IDF alignment rule. Linker assertions enforce descriptor/rodata adjacency.
The converter continues to merge only contiguous sections, preserving the
intentional page gap between rodata and text. Padding segments at address zero
are not mappings but count toward IDF's 16-segment image limit.

`tools/esp-image` host tests link over-aligned constants with both actual linker
scripts, reject the original three-mapping ELF, and inspect the corrected
image's descriptor, constants, text, MMU offsets, checksum and digest, also
checking P4's program-header mode. These are host/build checks; boot on
the bench board remains to be verified.

The clock controller qualifies CPLL before it selects it for the first
time. A failed programming or calibration attempt leaves the CPU on
XTAL and disables CPLL. A later request must qualify CPLL again.

Configure P4 pads with `Pin.apply`, then call `Pin.set_function` with the
board's SD or RMII function to select the direct IO MUX path.

## Code map

| File | Contents |
| --- | --- |
| `cpus/esp_riscv/esp32_p4.zig` | `Source` enum per revision (`soc/esp32p4/include/soc/interrupts.h`), parked line, `threshold_access` per revision, CLIC base 0x20800000 |
| `hal/clocks/hp_sys_clkrst.zig` | shared with the S31; the P4 passes `sys_parent = .mem` (P4 `clk_tree_ll.h:721`) |
| `hal/clocks/esp32_p4.zig` | sources, accepted rates, module gate table for SYSTIMER, UART, USJ, SD/MMC, EMAC |
| `hal/system/esp32_p4.zig` | startup order, core-1 park, FROM_CPU pend |
| `hal/cache.zig` | P4 arm: write back, invalidate and write back plus invalidate of an address range in the L1 data cache |
| `hal/ldo.zig` | the four EXT_LDO channels; VO4 for the SD IO bank |
| `hal/compatibility.zig` | `Chip.esp32_p4`, revision, `require_not_esp32_p4(module)` |
| `boards/esp32_p4_function_ev_board.zig` | [Board](#board) |
| `tools/esp-image` | `ChipId.esp32_p4` (0x0012), explicit revision limits, first mapped payload at 0x40000020 |
| `ld/esp32_p4/` | one layout per revision from the table above; flash IROM/DROM from 0x40000020 (`memory.ld.in:61-75`) |

## Blocks

"Bootloader state" means the IDF bootloader leaves it set.

| Block | P4 registers and sequence | Reused | New |
| --- | --- | --- | --- |
| CPU interrupts | CLIC, 32 external lines at IDs 16–47, 3 level bits (TRM §2.9.2; `clic_reg.h:13-18`). Interrupt matrix at 0x500D6000 (TRM ch. 14); source IDs per revision in [Revision deltas](#revision-deltas). | [esp-clic.md](esp-clic.md) whole, with its P4 deltas | `Source` enum, matrix base |
| Module clocks | `HP_SYS_CLKRST` per-module clock, source and reset fields, and the `LP_AON_CLKRST` peripheral resets (the SD/MMC and EMAC resets share `hp_sdmmc_emac_rst_ctrl`); shared words through `guarded_update` | S31 `hp_sys_clkrst.zig`, [esp-shared-registers.md](esp-shared-registers.md) | the P4 gate table |
| CPU clock | CPU = CPLL / `cpu_div`, MEM = CPU / `mem_div`, SYS from MEM, APB = SYS / `apb_div`; MEM ≤ 200 MHz, APB ≤ 100 MHz. Accepted rates per revision in [Revision deltas](#revision-deltas) (`esp_hw_support/port/esp32p4/rtc_clk.c:225-283`); IDF aborts on any other divider set because the hardware may correct a divider silently. CPLL goes to 400 MHz at app start (`rtc_clk.c:380`). Latch each divider set with `SOC_CLK_DIV_UPDATE` and a bounded poll. The source mux acts immediately, so transitions use XTAL while latching dividers and calibrating CPLL (`rtc_clk.c:172–182, 286–316, 415–422`). | S31 `Config` validation, exact accepted set, readback | rate table, CPLL program step |
| PMU and PVT | The bootloader moves the HP rail to the DCDC (`rtc_clk_init.c:58-118`) but does not run `pmu_init`. The app runs it before the clock switch, as IDF does: HP and LP system defaults, power-domain force defaults, then PVT automatic dbias (`pvt_auto_dbias_init`, `pvt_func_enable`, 1 ms settle), then on v3 the MSPI PHY power bit, two regulator-bias I²C writes and one MPLL calibration write (`esp_hw_support/port/esp32p4/pmu_init.c:207-223`, `pmu_pvt.c:78-103`). PVT is IDF's default on the P4 and its help says it is required for stable mass production (`esp_hw_support/Kconfig:390-398`), so MicroZig ports it rather than a fixed dbias. PVT dbias depends on eFuse block version and the stored HP/LP gap (`pmu_pvt.c:32-66`). | S31 regulator step structure, analog I²C master | the P4 sequence |
| SYSTIMER | `HP_SYS_CLKRST` SYSTIMER clock from XTAL; count kept from the bootloader | SYSTIMER driver and bounded read | the clock binding |
| GPIO, IO MUX | 55 pins, two banks; SD slot 0 uses function 0 and the wired RMII data/clock pins use function 3. MDC and MDIO use the matrix (IDF P4 `io_mux_reg.h` and `gpio_sig_map.h`) | `hal/gpio.zig` pin API, S31 second-bank code | P4 function numbers |
| Console | v1.4 selects UART0 through CP2102N; v1.5 selects USB Serial/JTAG (board guides cited below). For USJ, preserve the running SPLL and its 48 MHz divider (hardware defaults, also present with v5.x). Check PHY0 and the divider before opening the APB and PHY gates. | [usb_serial_jtag_logger.md](usb_serial_jtag_logger.md) | P4 clock and PHY binding |
| eFuse | base MAC; chip revision as in [Decisions](#decisions); block version and the PVT gap field | eFuse read helpers | field offsets |
| Watchdogs | the C6 `disable_at_boot` sequence, if the P4 SVD has the same fields | `hal/wdt/esp32_c6.zig` | binding |
| Core 1 | held as IDF's single-core mode holds it (`esp_system/port/cpu_start.c`) | S31 park | P4 bits |
| L1 and L2 cache | Internal-RAM entry invalidates external L1 windows, sets L2 to 128 KiB, 8 ways, 64-byte lines and invalidates it; HAL startup checks the result and 64-byte L1 D-cache lines. [Cache](#cache) | none | all |
| LDO | [LDO](#ldo) | none | all |

Startup starts in internal RAM: record L2 size, invalidate external L1 windows, set L2 mode, invalidate L2, then enter flash and clear BSS.
The remaining order in `hal/system/esp32_p4.zig`: watchdogs, core-1 park, CLIC init, SYSTIMER clock, PMU and
PVT, CPU clock, cache check. The VO4 LDO is not started at boot: the SD host enables it
([ESP32-P4 SD card](esp32-p4-sd-card.md)).

## Bootloader-state audit

Compared the local IDF **v5.5.1** bootloader sources with **v6.1.1** app startup.
This is source evidence for a v5.x loader, not a hardware qualification of the
board's particular v5.4-dev binary. Paths below are relative to `components/`.
MicroZig boots a flash-mapped, single-core image without PSRAM or flash writes.

| State | App action or evidence in the older bootloader |
| --- | --- |
| CPU/MEM/SYS/APB clocks | MicroZig already selects XTAL, programs and qualifies CPLL, latches dividers, selects CPLL and checks all rates; no dependency on the inherited 90/100 MHz rate. Matches v6.1.1 `esp_system/port/soc/esp32p4/clk.c:108-127` and `esp_hw_support/port/esp32p4/rtc_clk.c`. SYSTIMER source/gate and unit enable are also app-owned (`clocks.init_systimer`, `systimer.Unit.apply`); retaining its count is intentional. |
| Flash MMU and enabled buses | v5.5.1 `bootloader_support/src/esp32p4/bootloader_esp32p4.c:164-166` initializes cache/MMU. `bootloader_support/src/bootloader_utility.c:set_cache_and_start_app` (`:1036-1133`) selects page size, unmaps the old table, maps app IROM/DROM, calls the bus helpers and enables cache before entry. The P4 bus helpers are compatibility no-ops in both releases (`hal/esp32p4/include/hal/cache_ll.h:1021-1024` in v5.5.1, `:1255-1258` in v6.1.1). Preserve those app-specific mappings. v6.1.1 `cpu_start.c:513-521` only initializes its MMU HAL software context here; MicroZig has no MMU mapping API/context to initialize. |
| L1/cache enable and geometry | v5.5.1 `hal/cache_hal.c:60-91` enables the external-memory cache; its bus helpers are no-ops on P4. P4 L1 D-cache line size is hardware read-only 64 bytes (`soc/esp32p4/register/soc/cache_reg.h:438-445`), with bypass default off (`:118-124`). MicroZig still checks both. L2 size is **app-owned**, unlike the old assumption; v5.5.1's `cache_hal_init()` has no size argument or mode-setting call. See [Cache](#cache). MicroZig also performs the v6.1.1 app's external L1 invalidations (`hal/cache_hal.c:106-113`) before setting L2, removing entries from earlier bootloader mappings. It retains internal L1 data, including the live stack. The new `cache_ll_clk_init` is a P4 no-op (`cache_ll.h:71-74`); preload strategy changes in v6.1.1 affect performance, with no correctness dependency in this port. |
| PMA/cacheable RAM and alias | v5.5.1 `bootloader_support/src/bootloader_mem.c:bootloader_init_mem` calls `esp_cpu_configure_region_protection` under `BOOTLOADER_REGION_PROTECTION_ENABLE` (default y, `bootloader/Kconfig.projbuild:267-269`). `esp_hw_support/port/esp32p4/cpu_region_protect.c:38-82` makes flash/ROM/L2MEM cacheable and leaves the direct-access alias outside that whitelist, as in v6.1.1. Retain this state and test the alias on the bench. |
| PMU/DCDC/PVT | v5.5.1 `bootloader_esp32p4.c:156` calls `bootloader_clock_configure` → `rtc_clk_init`; `esp_hw_support/port/esp32p4/rtc_clk_init.c:58-76` sets regulator bias, enables DCDC, waits 1 ms, then disables the HP LDO. MicroZig already runs the v6.1.1 app's PMU defaults and eFuse-derived PVT sequence before its CPU clock switch. It does not rely on the loader having called `pmu_init`. |
| Watchdogs | v5.5.1 `bootloader_esp32p4.c:191` calls `bootloader_config_wdt` (`bootloader_support/src/bootloader_init.c:65-100`), which can leave RWDT armed into the app. MicroZig explicitly disables both timer-group watchdogs, RWDT and SWD in `system.early_init`; no assumption that the loader disabled them. v6.1.1 `cpu_start.c:sys_rtc_init` also handles inherited watchdog state. |
| USB Serial/JTAG PHY and clock | MicroZig already writes `PHY_SEL=0, USB_PAD_ENABLE=1`, exactly v6.1.1 `esp_hal_usb/esp32p4/include/hal/usb_serial_jtag_ll.h:212-217` (`phy_set_defaults`, called by the app driver). It opens APB/48 MHz gates and checks PHY routing. SPLL enable=1 and USB divider=9 are hardware defaults in v5.5.1 `soc/esp32p4/register/soc/lp_clkrst_reg.h:845-851,906-912`; both loader versions correct the ECO0 SPLL divider to 480 MHz in `bootloader_hardware_init`. Neither app startup retunes the running USB clock. Retain it, check the gate/divider, and avoid disrupting host attachment. |
| Flash/MSPI | v5.5.1 `bootloader_esp32p4.c:183` calls `bootloader_init_spi_flash`. `bootloader_support/bootloader_flash/src/bootloader_flash_config_esp32p4.c:45-53,225-257` selects SPLL, configures the flash clock, resumes/unlocks flash, sets mode, timing and size, then enables cache. MicroZig retains that working read configuration and does not change SPLL/MSPI when switching CPU clocks. v6.1.1 `cpu_start.c:607-639` additionally applies app-selected flash modes and timing tuning; MicroZig requests no such transition, octal mode, PSRAM, flash writes or dynamic mappings. Bootloader flash speed is retained, not promised to equal the app header's 80 MHz field. |

The audit makes L2 layout and external L1 invalidation app-owned; it found
no further v6-only bootloader prerequisite in these paths.
The USB clock comment now identifies hardware defaults rather than attributing
them to the bootloader. Actual v5.4-dev operation still requires the bench run.

## Cache

- **Startup layout.** Both revisions first invalidate the L1 instruction and data cache
  entries for flash (`0x40000000`–`0x44000000`) and PSRAM
  (`0x48000000`–`0x4C000000`), as `hal/cache_hal.c:106-113` does.
  Addresses come from `soc/esp32p4/include/soc/ext_mem_defs.h:34-44`;
  `Cache_Invalidate_Addr` maps are 3 for both I-caches and 16 for D-cache
  (`cache_ll.h:503-528`). They then call ROM `Cache_Set_L2_Cache_Mode(9, 8, 3)` followed by
  `Cache_Invalidate_All(1 << 5)`: 128 KiB, 8 ways, 64-byte lines, L2 map. These are
  the literal arguments used by IDF v6.1.1 `hal/cache_hal.c:57-76`, with the default
  size and line size from `esp_system/port/soc/esp32p4/Kconfig.cache:3-45` and ROM
  enum values from `esp_rom/esp32p4/include/esp32p4/rom/cache.h:96-110, 231`.
  Both ROM linker sets export the same two addresses (`esp32p4.rom.ld` and
  `esp32p4.rom.eco0_4.ld:182, 194`). The later HAL check requires the size register
  to equal `0x200` (bit 9); the L1 D-cache 64-byte line and enabled checks remain.
  The boot line includes the raw pre-set register as `l2_at_entry=0x...`.
- **Placement and ordering.** IDF's `IRAM_ATTR call_start_cpu0` clears BSS, calls
  `ext_mem_init` → `cache_hal_init`, then initializes RTC/PMU and MSPI, before
  permitting external-memory accesses (`esp_system/port/cpu_start.c:975-1013`,
  `:492-521`; `hal/cache_hal.c:106-113`; `hal/cache_hal.c` is linked into internal RAM).
  MicroZig's entry, mode setter and snapshot occupy a separate 1 KiB `BOOT_RAM`
  region, at `0x4FFADBC0` on v3 and `0x4FF2B7C0` on v1, below the loader and
  outside every 128/256/512 KiB L2 allocation. The stack ends immediately below
  that region. Only internal RAM, registers, immediates and ROM are used across
  the mode change; MIE is clear and core 1 has not been started. This precedes
  the flash-resident BSS helper, so no initialized app data, BSS or flash code
  is needed for the transition. The initialized snapshot is outside BSS and
  survives its clearing. As in IDF, layout setup precedes PMU/CPU-clock setup.

| Startup phase | Owner, permitted events and exit |
| --- | --- |
| Entry | Core 0, MIE clear; bootloader has loaded `BOOT_RAM`; stack is in layout-independent internal RAM. No app or ISR cache client exists yet. |
| Set/invalidate | External L1 invalidation, L2 mode set, then L2 invalidation via entry-only ROM calls; snapshot is written once, no logging, flash, ordinary `.data` or BSS access. ROM owns completion, matching IDF's blocking startup calls. |
| Normal startup | Only after invalidation returns, enter flash and clear BSS; core 1 stays parked. The HAL checks the size and L1 geometry before peripherals use app buffers. |
| Runtime | Snapshot is read-only; the L2 layout is fixed. `configure_l2` is not a runtime reconfiguration API. |

- **Geometry.** L1 data cache 64 KB with 64-byte lines; L1 instruction cache 16 KB; internal memory is
  cached at level 1 and the L2 cache serves external memory (TRM §9.3.3.2; IDF `hal/esp32p4/include/hal/cache_ll.h:43-44`
  for the levels and `:1165-1173` for the 64-byte line).
- **Two views of L2MEM.** 0x4FFx_xxxx is cached; 0x8FFx_xxxx is the same RAM without the cache
  (`SOC_NON_CACHEABLE_OFFSET_SRAM` 0x40000000, `soc/esp32p4/include/soc/soc.h:223`). The TRM says cacheability follows
  the CPU's PMA (v5.5.1 `esp_hw_support/port/esp32p4/cpu_region_protect.c:38-82`,
  called by the bootloader with region protection enabled, its default), so `selftest_p4` proves the alias is uncached before a driver relies on it
  (a write through the alias is visible through the cached view only after an invalidate, and a cached write is not
  visible through the alias until a write-back).
- **API.** `hal.cache.writeback(range)`, `invalidate(range)` and `writeback_invalidate(range)` on L1 data.
  Invalidate uses the same bounded hardware sync as write-back, with one invalidate command. The ROM's `Cache_Invalidate_Addr` has no caller-controlled timeout. Write-back
  must not call the ROM's `Cache_WriteBack_Addr` or `Cache_WriteBack_Invalidate_Addr` as they are: IDF flags them as
  losing syncs (`ESP_ROM_CACHE_WRITEBACK_NEEDS_SYNC_TWICE_MAP`, `esp_rom/esp32p4/esp_rom_caps.h:32`) and links its own
  versions that issue the `CACHE_SYNC_CTRL` write-back twice (`esp_rom/patches/esp_rom_cache_writeback_esp32p4_esp32s31.c`,
  `esp_rom/CMakeLists.txt:54-56`). MicroZig implements the patched sequence on the `CACHE` registers. A lost
  write-back means the DMA sends stale bytes, so `selftest_p4` writes a pattern, writes it back and reads it
  through the uncached alias, many times over distinct lines. A range that does not start and end on a 64-byte boundary is a
  programming error (panic): IDF rejects unaligned memory-to-cache syncs for the same reason
  (`esp_mm/esp_cache_msync.c:111-135`), because invalidating a partial line drops a neighbour's write.
- **Rule for DMA.** A DMA descriptor is touched by the CPU only through the uncached alias. A DMA data buffer is
  64-byte aligned and a whole number of lines; it is written back before the DMA reads it, invalidated
  before the DMA writes it (so no dirty line is evicted over the DMA's data) and invalidated again before
  the CPU reads it. Zephyr's `drivers/ethernet/eth_esp32.c:45-57` uses the alias for descriptors; IDF pads
  descriptors to 64 bytes and syncs them (`esp_hal_emac/include/hal/emac_hal.h:30-33`). The alias avoids a
  descriptor sharing a line with its neighbour, which a write-back would overwrite while the DMA owns it.
  Alias conversion accepts sub-line descriptors in application RAM. Maintenance still requires whole lines.

## LDO

The SD slot's IO bank (VDD_IO_4) is powered by on-chip LDO channel 4, net `ESP_LDO_VO4`, labelled "1V8/3V3(SDIO)"
(Board schematic v1.5.2). The P4X board guide says software must set the voltage and enable VO3 and VO4
(`esp32-p4x-function-ev-board/user_guide.rst:168-170`); the IDF bootloader does not. `hal.ldo`
programs a channel to a voltage and enables it, following IDF `esp_hw_support/ldo/esp_ldo_regulator.c` and
`esp_hal_pmu/esp32p4/include/hal/ldo_ll.h`. Phase 1 uses 3300 mV only (UHS-I 1.8 V is out of scope). Errata
ANALOG-765: on v3.0 the output regulators are unreliable while the peripheral power domain is off; phase 1
never powers that domain down.

## Board

ESP32-P4-Function-EV-Board (schematic v1.5.2; the P4X board matches IDF and Zephyr pin maps for these signals).

| Signal | GPIO | Fact | Source |
| --- | --- | --- | --- |
| SD CLK, CMD, D0–D3 | 43, 44, 39, 40, 41, 42 | SDMMC slot 0 IO MUX pins; 51 kΩ pull-ups to VO4 | schematic p. 5; IDF `esp_hal_sd/esp32p4/include/soc/sdmmc_pins.h:9-21` |
| SD card power | n/a | 3.3 V through Q8 (AO3401A), gate pulled low by R229, so on by default; `SD_PWRn` (GPIO45) reaches the gate only through R230, fitted NC | schematic p. 5 |
| SD card detect | none | CD contact goes to test point TP10 only | schematic p. 5; ESP-BSP `SDMMC_SLOT_NO_CD` |
| RMII REF_CLK | 50 | 50 MHz from the IP101GRI (own 25 MHz crystal), input to the P4 | schematic p. 2, 5; IDF `esp_eth/include/esp_eth_mac_esp.h:232-272` |
| RMII TX_EN, TXD0, TXD1 | 49, 34, 35 | GPIO34 and GPIO35 are strapping pins; GPIO35 is BOOT_MODE | same; DS Table 3-3 |
| RMII CRS_DV, RXD0, RXD1 | 28, 29, 30 | | same |
| MDC, MDIO | 31, 52 | | same |
| PHY reset | 51 | active low | schematic; IDF `examples/ethernet/basic` |
| PHY address | 1 | AD0 pulled up (R141), AD3 pulled down (R140): "PHY Address 0b(0xx1)" | schematic note; Zephyr `esp32p4x_function_ev_board_hpcore.dts:210-224` |
| Console v1.5.2 (default `-Dp4_board=v1_5`) | USB-C | P4 USB Serial/JTAG | esp-dev-kits `user_guide.rst`, Hardware Revision Details |
| Console v1.4 (`-Dp4_board=v1_4`) | 37 TX, 38 RX | CP2102N UART0 at 115200; auto-download on CHIP_PU/GPIO35; GPIO24/25 only at J1 | esp-dev-kits `user_guide_v1.4.rst`, ports table and J1 |
| UART0 TX, RX | 37, 38 | header J1 | board guide |

The bench confirms the PHY address and REF_CLK before the Ethernet code depends on them: MDIO reads of
registers 2 and 3 (PHY ID) at addresses 0–31.

## Prior art

- PR #200 (ESP32-S31): [esp-clic.md](esp-clic.md), `hp_sys_clkrst.zig`, the "not ported" pattern and the
  `SELFTEST s31 … DONE pass=N fail=M` convention, which the P4 copies as `SELFTEST p4`.
- PR #111 (H2) and the C6 HAL: watchdog sequence, SYSTIMER, logger.
- IDF v6.1.1: the boot, clock, cache and LDO sequences cited above. MicroZig bounds every wait and checks
  every readback instead of assuming it.
- Zephyr (`soc/espressif/esp32p4`, boards `esp32p4_function_ev_board` and `esp32p4x_function_ev_board`) and
  esp-hal (P4 v3.x only; SD/MMC and Ethernet marked partial): used to cross-check pin maps and cache handling.

## Shared patterns

- [ESP CLIC trap path and interrupt API](esp-clic.md)
- [ESP shared registers](esp-shared-registers.md)
- [USB Serial/JTAG logger](usb_serial_jtag_logger.md)
- [ESP32-S31 bring-up](esp32-s31.md): block-by-block structure and the clock tree code this reuses.

P4 shares the two-bank GPIO operations with S31. The P4 input matrix starts at signal 1, uses
0x3E and 0x3F for constant inputs, and hands GPIO0–15 back through individual LP IO MUX pad words
(IDF `soc/esp32p4/include/soc/gpio_pins.h`, `register/hw_ver3/soc/gpio_reg.h` and
`esp_hal_gpio/esp32p4/include/hal/rtc_io_ll.h`). Phase 1 reserves GPIO24–27 for the internal USB PHYs.
The no-wiring GPIO nesting test drives GPIO48 at J1 (schematic sheets 2–3).

## Contracts of other docs

The P4 is the second implementation of the portable SD and network layers. These are the places where
those layers turned out to be CH32V307-shaped, and what changes. Details and consumer traces are in the
two peripheral docs.

| Doc or file | Contract now | Change | Why | Who else is affected |
| --- | --- | --- | --- | --- |
| `drivers/src/storage/sd_card.zig`, [ch32v307-sd-card.md](sd-card.md#host-controller-contract) | a write starts its data path after the command's R1 | `start_data` before `start_command` for writes as for reads; the host starts sending after the response | the P4 host must know about the data phase when it issues the command (TRM §59.4.3.1) | CH32V307 host: starts its data path when it sees the response. CH32 SD bench rerun. |
| `drivers/src/base/SD_Host.zig`, `sd_card.zig` | DMA buffers are 4-byte aligned; the bounce block is `align(4)` and never checked | `Host.dma_alignment` (CH32V307 4, P4 64); the direct check and the bounce block use it; `init` requires `dma_capable(bounce)` | cache lines (TRM §9.3.3.2); a card placed in memory the DMA cannot reach | CH32V307 declares 4; behavior unchanged |
| `sd_card.zig`, [ch32v307-sd-card.md](sd-card.md#host-controller-contract) | `stop_data(host)` takes no poll hook and releases its path immediately | `stop_data(host, poll)`; it releases its path within bounded waits that run the hook on every turn | the P4 abort waits on controller resets (up to 500 ms each), which must not stall the Ethernet ring | CH32V307 host takes the argument and ignores it; the simulated host gains a waiting instance |
| [ch32v307-sd-card.md](ch32v307-sd-card.md), [base-interfaces.md](base-interfaces.md) | the portable host contract and the `BlockDevice` trace live in the CH32 doc, and `base-interfaces.md` links there | they move to a portable `docs/design/sd-card.md`; CH32 specifics (CMDSENT, RESPCMD, DTIMER, the 64- and 18-clock guards) stay in the CH32 doc; both links and the `SD_Host.zig` doc comment point to the new doc | the contract is not CH32's | none |
| `port/wch/ch32v/src/hals/eth/checksum.zig` | the frame parser, the software TCP checksum and the RX decision live in the CH32 port, typed by CH32 ring enums | the parser, software verification and RX decision move to `drivers/src/net/frame_checksum.zig` with a portable `HardwareCheck` status; CH32 keeps its TX insertion policy and maps its descriptor status onto `HardwareCheck` | the P4 link needs the same software fallback for frames its MAC bypasses | CH32V307 imports it; its host tests move with it (`port/wch/ch32v/build.zig` test list and the `drivers` test root) |

Unchanged after review: the `Link` vtable (copy-in `recv`, copy-out `send`, up/down state, batch end),
`Options.ChecksumOffload` (the P4 delegates the same IPv4 header and TCP checks as the CH32V307: UDP and
ICMP checksums cover reassembled datagrams, which lwIP checks after reassembly, so a link cannot vouch for
them frame by frame; [esp32-p4-ethernet.md](esp32-p4-ethernet.md#checksums)), the `BlockDevice` interface,
the `Poll` hook's meaning, `max_blocks` (160 fits both hosts), `dma_capable`, and the `PinRouteChanged` error, which
stays a CH32V307-only result (the P4 never returns it; renaming it would change a public error set for no
behavior).

## Evidence

`selftest_p4` on the ESP32-P4-Function-EV-Board, no wiring, output over the selected USB Serial/JTAG or CP2102N UART console; host tests in `build.zig`.
SD and Ethernet evidence is in their docs.

| Claim | Check |
| --- | --- |
| Console | `uart0` or `usj` report identifies the selected console; host selection tests and self-test builds for both board and silicon families; hardware run pending |
| UART divider | host tests for XTAL selector 0, 40 MHz and 300/9600/115200/1000000/2500000 baud; no dependence on CPU clock |
| image boots | banner with chip revision, MAC, configured L2 size and raw `l2_at_entry`; `esp-image` host test for id 0x0012 and the revision fields |
| CPU features | FP multiply-add; on v3 a Zba, a Zbb and a Zbs instruction give known results |
| clocks | per accepted rate, `read_frequencies` and a `cycle` count over a SYSTIMER interval within 1 % |
| IO MUX | GPIO48 selector readback after selecting the board's SD and RMII function numbers |
| CLIC | the [esp-clic.md](esp-clic.md#evidence) checks, on the P4 |
| cache alias | the four-way write-back and invalidate check in [Cache](#cache) |
| LDO | VO4 enable and 3300 mV bypass field readback. Card identification belongs to the SD host bench. |
| "not ported" | an example that uses an unported module fails with the message |
| C3/C6/H2/S31 unchanged | existing `zig build test` and example builds |

## Open questions

- Which chip revision is on the board in hand (first bench reading).
- The VO4 reset state is not documented; the SD host always programs it.
- The DS says RMII may be routed through the GPIO matrix (Table 2-8 footnote); IDF uses fixed IO MUX pins.
  Phase 1 uses the IO MUX pins, which the board wires.

## HP UART and board console

The UART0/1 API reuses the C6 foreground-only driver and `uart/timing.zig`.
IDF v6.1.1 `esp_hal_uart/esp32p4/include/hal/uart_ll.h` supplies the P4
clock/reset and memory-power bindings. Source selector 0 is XTAL (40 MHz).
UART0/1 predividers occupy `PERI_CLK_CTRL111/112`, sharing words with
other UART gates: updates mask local interrupts. Baud-divider rounding follows
MicroZig's C6 policy. GPIO matrix signal IDs 10/13 match P4 `gpio_sig_map.h`.

The design review checked these tables against the C6 prior art and IDF before implementation.

| Phase | Hardware | Transition owner | Exit |
| --- | --- | --- | --- |
| configuring | reset, clock and sync updates | exclusive foreground owner | bounded update handshake or Timeout |
| ready | RX collects bytes | foreground | read/write/init |
| transmitting/receiving | FIFO and shifter operate | hardware; foreground polls | transfer count or deadline |

| State | Owner | Guard |
| --- | --- | --- |
| UART registers and pin routing | one foreground caller | no concurrent ISR, DMA, ROM writer or second handle |
| shared clock words | module clock controller | local interrupt critical section |
| console formatting buffer | logging call | stack; foreground only |

| Event | Handling in ready/transfer | During init |
| --- | --- | --- |
| RX errors | latched; checked before and after reads | FIFO reset, then W1C clear |
| FIFO progress | poll count; flush includes shifter | destructive reset |
| update complete | no pending configuration | bounded poll, 100 ms total |

| Entry | configuring | ready/transfer |
| --- | --- | --- |
| init/connect_pins | exclusive caller only | destructive init; no concurrent transfer |
| try_read/try_write/error access | prohibited | immediate FIFO access |
| blocking read/write/flush | prohibited | explicit timeout; null permits unbounded wait |
| console diagnostic/log | prohibited | 500 ms logging deadline; diagnostic caller chooses deadline |

| Timing/spec rule | Source | Evidence |
| --- | --- | --- |
| 12.4 baud divider, 8-bit predivider | IDF P4 `_uart_ll_set_baudrate` | host standard-rate tests |
| XTAL selector 0 | IDF P4 `uart_ll_set_sclk` | host source test; startup clock independence |
| GPIO37/38 UART0; bridge connector on v1.4 | esp-dev-kits `user_guide_v1.4.rst` ports/J1 tables | builds only; bench pending |

No new portable interface or interrupt state machine is introduced. The v1.4
UART console must be called from foreground code; it does not provide the USJ
logger's interrupt-safe buffering. Both board revisions use `board.console`.
