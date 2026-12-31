# Design docs

One short document per subsystem: what it is for, where the code is, what must stay true, and
which other parts of the tree solve the same problem. They exist so that a new feature can reuse a
pattern by reading a page instead of re-reading the source.

A design doc describes the code; it never replaces it. It points at files and symbols instead of
copying them, and it stays short (one to three screens). It holds only what stays true until the
design changes: no commit ids, test counts, run results or timings, which belong in git and CI.

## Keeping a doc current

One rule: **if a PR changes a documented behavior or contract, it updates the design doc in the
same PR.** If the doc still describes the code accurately, leave it alone; git records when the
doc changed.

For example, a Wi-Fi logging change leaves [`interrupts.md`](interrupts.md) alone. A change to when
ESP-NOW releases its routing owner during teardown updates the ownership rule there and names the
test that protects the new behavior.

To help reviewers find these, the Lint workflow lists in the job summary every doc whose
`Covers:` paths a PR touches
([`scripts/design_docs/touched_docs.py`](../../scripts/design_docs/touched_docs.py)). A match
says where to look; the reviewer decides whether a documented claim needs updating.

## Design first

An interrupt-driven driver, a new `drivers/src/base/` interface, or any feature where foreground
code and an ISR or the hardware share a state machine, polled drivers included, gets its design
reviewed before the code ([`AGENTS.md`](../../AGENTS.md) rule 8): the tables from
[`DRIVER_DESIGN.md`](../../DRIVER_DESIGN.md) and the prior art in this tree. The PR records that
review. The design sketch becomes a maintained doc here once it holds decisions future
contributors will need; until then it can live in the PR.

## Format

Copy [`TEMPLATE.md`](TEMPLATE.md). Under the title, a `Covers:` line lists every file or
directory (trailing `/`, comma-separated plain paths) the doc makes claims about:

```
Covers: core/src/interrupt.zig, port/espressif/esp/src/hal/radio/
```

Sections, in order (leave out a section that does not apply; never leave a heading empty):

1. **Purpose**: what the subsystem does and what it does not, in a few lines.
2. **Code map**: `path:symbol` pointers to the entry points and the main types.
3. **Invariants**: what must stay true, as rules a reviewer can check.
4. **Design tables**: for a state machine shared by foreground code and an ISR or the hardware
   (polled included), the tables from `DRIVER_DESIGN.md` (phases, ownership, events × phases,
   entry points × phases, timing budget, spec rules); for an interface, the consumer trace.
   Hardware numbers cite the datasheet (document and section).
5. **Prior art**: other code in this tree, or a vendor reference whose licence allows reading,
   that solves the same problem; what this design reuses from it and why it differs.
6. **Shared patterns**: links to the docs below that this subsystem uses, instead of restating them.
7. **Evidence**: durable evidence only. Name the test that protects each invariant, or the board
   and self-test that validated a hardware behavior. Totals and per-run results stay in CI.
8. **Open questions**: known gaps, each one line, with an issue link where one exists.

## Index

| Doc | Covers |
| --- | --- |
| [Interrupt handling and ISR routing](interrupts.md) | core interrupt API, vector tables, singleton routing |
| [Cortex-M main stack protection](cortex-m-stack-protection.md) | stack limit register or MPU guard, linker bounds, heap claims, second core |
| [ESP Wi-Fi handle](esp-wifi-handle.md) | Wi-Fi ownership, lifecycle and vendor event routing |
| [ESP USB Serial/JTAG logger](usb_serial_jtag_logger.md) | logger queue, reattach hold, and replay |
| [ESP32-C3 deep sleep](esp32c3-sleep.md) | RTC timer and GPIO wake, boot cause, retained memory, and recovery |
| [ESP32-H2 sleep and low-power support](esp32h2-sleep.md) | PMU sleep, wake sources, LP timer, RTC watchdog, and USB recovery |
| [ESP32-C6 LP core across deep sleep](esp32c6-lp-core.md) | Independent LP execution, boot attach, deep wake and retained results and faults |
| [ESP RTOS](esp-rtos.md) | task lifecycle, blocking waits, tick service and scheduler placement |
| [ESP USB Serial/JTAG across sleep](esp-usb-sleep.md) | when sleep detaches and reattaches the port on the C3, C6, H2 and S31, and which budget each wait uses (design) |
| [ESP radio stack and coexistence](esp-radio.md) | common radio lifetime, coexistence adapter, blob OS interface |
| [RTT logging](rtt.md) | SEGGER RTT control block and locks on Arm and RISC-V |
| [USB device stack](usb-device.md) | portable USB device core, controller ports, and class drivers |
| [Network and lwIP](network.md) | lwIP build, Ethernet netifs, buffer ownership and execution context |
| [CYW43439 Wi-Fi lifecycle](cyw43439-wifi.md) | station and access point phases, failed AP start and stop, teardown retry |
| [DHCPv4 server](dhcp-server.md) | the shared access point DHCP server module and its callers |
| [Base driver interfaces](base-interfaces.md) | portable driver contracts, HAL adapters and consumers |
| [Inertial measurement units](imu.md) | generic IMU interface, FIFO streaming, chip timestamps, motion events |
| [Attitude estimation](attitude.md) | Fusion AHRS over the IMU interface, gap handling, board mount measurement |
| [LIS3DH accelerometer](lis3dh.md) | the first chip without a gyroscope behind the IMU interface, FIFO overwrite guard, motion events |
| [nRF52840 IEEE 802.15.4 radio](ieee802154.md) | portable 802.15.4 interface and nRF52840 driver |
| [IEEE 802.15.4 sniffer](ieee802154-sniffer.md) | live Wireshark capture over any 802.15.4 radio |
| [IEEE 802.15.4 enhanced MAC](ieee802154-enhanced.md) | secured enhanced ACKs, CSL, timed transmit and receive for Thread |
| [nRF52840 peripheral drivers](nrf52840-peripherals.md) | timers, GPIOTE and PPI, ADC, PWM, PDM, QSPI, NVMC: who owns what beside the radios, and when DMA memory is free |
| [nRF52 hard float](nrf52-fpu.md) | hard-float ABI, Nordic archives, FPU state at startup, in interrupts and in sleep |
| [nRF52840 PWM audio, addressable LEDs and capacitive touch](nrf52840-pwm-audio-touch.md) | double-buffered PCM through PWM, WS2812 sequences, hardware-timed touch |
| [Bluetooth LE host](ble-host.md) | the shared Zig host: application API, GATT, pairing, bonds and limits |
| [nRF52840 Bluetooth LE](nrf-ble.md) | SoftDevice Controller glue, MPSL ownership, the BLE host's internal operation rules |
| [nRF52840 Bluetooth LE and IEEE 802.15.4 coexistence](nrf-ble-ieee802154-coex.md) | MPSL timeslots for the 802.15.4 driver, resource moves, preemption outcomes |
| [ESP shared registers and the SYSTIMER counter read](esp-shared-registers.md) | atomic updates of multi-owner ESP registers, bounded counter snapshot |
| [ESP32-C6 SYSTIMER guard](esp-systimer-guard.md) | how `hal.time` and the RTOS tick survive a counter that loses bits (design) |
| [ESP RAM placement check](esp-ram-placement.md) | linked-image check for flash references in code that runs with the flash cache off |
| [ESP flash, partition table and NVS](esp-flash-nvs.md) | cache-safe flash access, image protection, ESP-IDF-compatible NVS and its power-loss order |
| [ESP RSA accelerator](esp-rsa.md) | engine claim, interrupts enabled while it runs, who may stop its clock |
| [Key-value flash store](kv-store.md) | power-loss-safe store on raw flash, flash backends per port |
| [ESP32-C6/H2 IEEE 802.15.4 radio](esp-ieee802154.md) | portable radio implementation design, ESP MAC backend and harness |
| [ESP32-C6 IEEE 802.15.4 coexistence](esp-ieee802154-coex.md) | selecting portable MAC coexistence with Wi-Fi, BLE or both, live shared reset and hardware qualification |
| [ESP32-H2 Bluetooth LE and IEEE 802.15.4 coexistence](esp32-h2-ieee802154-coex.md) | what the H2 changes in the C6 coexistence design: clocks, bus master, baseband proof, limits |
| [ESP32-H2 BLE controller](esp32-h2-ble.md) | Shared C6/H2 BLE controller core and the H2 opt-in |
| [CH32V307 Ethernet](ch32v307-ethernet.md) | built-in MAC and 10BASE-T PHY as a network link |
| [Portable SD card](sd-card.md) | SD protocol, host contract, block device consumers |
| [CH32V307 SD card](ch32v307-sd-card.md) | SDIO host, SD protocol, block devices, pins shared with Ethernet |
| [Thread over OpenThread](openthread.md) | OpenThread platform layer over the 802.15.4 interface |
| [Thread border router](thread-border-router.md) | Thread to Wi-Fi on one ESP32-C6: OpenThread's services over lwIP, NAT64, loss limits on the shared radio (design) |
| [OpenThread radio co-processor](openthread-rcp.md) | Spinel over HDLC to a Linux Thread host, frame counters across host restarts, CDC and UART transport |
| [RP2xxx PIO](rp2xxx-pio.md) | compile-time assembler, state machine and program memory allocation, runtime HAL, RP2350-only features |
| [RP2350 SHA-256 accelerator](rp2350-sha256.md) | engine lease, CPU and DMA feed, std-shaped hash type |
| [RP2350 Non-secure images](rp2350-non-secure.md) | what `hal.init` does in a Non-secure image, the Secure-stage contract, the launcher self-test |
| [Thread on the ESP32-C6 and ESP32-H2](esp-openthread.md) | Thread 1.4 radio contracts on the ESP MAC, crypto accelerators, entropy, examples (design) |
| [Zigbee stack choice](zigbee.md) | candidate stacks, licences, porting surface, and why the ESP Zigbee core |
| [Zigbee on ESP](zigbee-esp.md) | ESP Zigbee package over the 802.15.4 interface: radio, alarms, datasets and crypto |
| [Zigbee application API](zigbee-api.md) | portable endpoints, clusters, attributes, commands and commissioning over a Zigbee backend |
| [ESP CLIC trap path and interrupt API](esp-clic.md) | CLIC levels, threshold and nesting for the S31 and P4, consumer trace |
| [ESP32-S31 bring-up](esp32-s31.md) | target, board, clocks and regulator step, TRNG, PSRAM, RAM reclaim and memory protection |
| [ESP32-S31 multicore and FP contexts](esp32-s31-multicore.md) | One-shot secondary launch, local CLIC, FROM_CPU doorbells and eager core-0 task FP state |
| [Sv32 address spaces and unprivileged code](sv32.md) | portable Sv32 page tables, running U-mode code on the ESP32-S31, faults and bus security |
| [ESP32-S31 peripheral phase](esp32-s31-peripherals.md) | clock and reset leases, GDMA on three buses, and the peripheral drivers built on them |
| [ESP32-P4 bring-up](esp32-p4.md) | P4 core 0, revisions, clocks, cache, LDO, Function-EV-Board, interface changes for SD and Ethernet |
| [ESP32-P4 SD card](esp32-p4-sd-card.md) | SD/MMC host as the second `SD_Host`, cache rules, data-arming and alignment changes |
| [ESP32-P4 Ethernet](esp32-p4-ethernet.md) | EMAC and IP101GRI as the second Ethernet `Link`, portable clause 22 PHY, RX checksum offload |
| [RP2xxx sleep, dormant and POWMAN low power](rp2xxx-low-power.md) | RP2040/RP2350 sleep and dormant entry, clock restore, wake sources, POWMAN P1 restart and wake reason |
| [WCH CH32V ADC, timers, flash, watchdogs, RTC and CAN](ch32v-peripherals.md) | CH32V20x/V30x HAL drivers, family differences, USBD and CAN sharing |
| [SAMD21 startup, clocks and time base](samd21.md) | SAMD21 chip definition, startup order, clock choices, SysTick time base, UF2 memory layout, Circuit Playground Express board |
| [SAMD21 DMA controller](samd21-dmac.md) | channel claims, one-block transfers, results, stopping a transfer, priorities, rings for audio |
| [SAMD21 SERCOM drivers](samd21-sercom.md) | interrupt-driven I2C with bus recovery, SPI, UART, NeoPixels through SPI, time sharing of SERCOM5 |
| [SAMD21 ADC](samd21-adc.md) | averaged single readings against the supply, saturation, sharing with touch and audio |
| [SAMD21 external interrupts](samd21-eic.md) | interrupt lines, pins that share a line, edges and levels, lines as events |
| [SAMD21 watchdog and reset cause](samd21-watchdog.md) | time-out, closed window, early warning and always-on mode, whatever an earlier image left; the lock of its clock; what a time in microseconds promises |
| [SAMD21 infrared](samd21-infrared.md) | carrier and envelope by timers and DMA, capture of received marks, NEC protocol, timer ownership of the port |
| [SAMD21 audio](samd21-audio.md) | PDM microphone over a DMA ring, decimation; DAC output from a sample queue, amplifier switching |
| [SAMD21 capacitive touch](samd21-touch.md) | PTC measurements, which register facts rest on FreeTouch and how they are tested |
| [SAMD21 USB device](samd21-usb.md) | full-speed device behind the shared stack: EP0 arms that do not outlive their SETUP, retirement in place, polled or from its interrupt; the self-tests' console over USB |
| [SAMD21 low power and RTC](samd21-low-power.md) | idle and standby sleep, time across standby, wake by RTC and pin, date across resets, how a board without a meter proves a standby |
| [SAMD21 PWM](samd21-pwm.md) | whole pulses from the TCCs, pads and channels at compile time, updates between periods, sharing with infrared, why there is no common PWM interface (design) |
| [CH32V203 UF2 loader](ch32v203-uf2-loader.md) | resident USB loader for the QT Py CH32V203, watchdog return path, image contract |
| [CH32V startup and time base](ch32v-startup.md) | clock handoff, time-base ownership, startup profiles and driver admission |
| [STM32WLE5 port and the Wio-E5 Development Kit](stm32wle5.md) | clocks, time base, serial ports, watchdog, board wiring, flashing and recovery |
| [Wio-E5 serial loader](stm32wle5-serial-loader.md) | resident loader that a host enters by a reset through DTR: contract with the image, session, installation |
| [SX126x LoRa radio](sx126x-lora.md) | portable LoRa packet driver, the STM32WLE5's built-in radio, transmitting in the United States |
| [EFR32MG24 port and the XIAO MG24](efr32mg24.md) | chip and board, bus security, startup, clocks, time base, flashing and recovery, phases of the port (design) |
| [EFR32MG24 peripheral drivers](efr32mg24-peripherals.md) | LDMA, UART, SPI, I²C, TIMER, PWM, IADC, watchdog, and internal flash for the key-value store |
| [EFR32MG24 crypto hardware](efr32mg24-crypto.md) | Secure Engine mailbox, random numbers, SHA-256, P-256, RADIOAES blocks, provider bindings |
| [EFR32MG24 low power](efr32mg24-low-power.md) | EM1, EM2 and EM4, wake by time and pin, time across sleep, sleep rules of the drivers, recovery of a sleeping board, what deep sleep with the radio needs |
| [EFR32 radio](efr32-radio.md) | RAIL and its licences, library download, Bluetooth LE option, radio trial (design) |
| [EFR32MG24 IEEE 802.15.4 driver](efr32-ieee802154.md) | the portable 802.15.4 radio over RAIL: launch, ACKs, timing, recovery, self-test |
| [Thread on the EFR32MG24](efr32-openthread.md) | Thread node and radio co-processor: receive rules of the RCP hooks, DMA serial port, bindings (design) |
| [EFR32MG24 Bluetooth LE controller](efr32-ble.md) | the vendor link layer behind `HCI_Transport`: its interrupt, memory, random numbers and packet encryption |
| [CI selection and image comparison](ci.md) | when jobs run, port selection from the build files, package cache, firmware image comparison |
| [nRF52840 CryptoCell CC310](nrf-cc310.md) | register-level P-256 and SHA-256 for BLE SMP and OpenThread, comptime opt-in |
| [ESP32-C6/H2 ECC blinded secret multiplication](esp-ecc-blinding.md) | multiplicative scalar blinding on the ECC accelerator, shared branch-free P-256 primitive and two-call driver and their gates, secret-point rule, RNG contract and failure, per-revision timing qualification, C6 feasibility image (design) |
