# OpenThread radio co-processor

Covers: modules/openthread/, core/src/core/usb/drivers/CDC.zig, examples/nordic/nrf5x/src/openthread_rcp.zig, examples/nordic/nrf5x/src/openthread_rcp_uart.zig

## Purpose

An image that makes a MicroZig chip the radio of a Thread host stack on Linux: `ot-br-posix`
(`otbr-agent`) or `ot-daemon` runs MLE, routing, the network key and the settings; the chip runs
OpenThread's radio-only build and answers Spinel frames carried in HDLC-lite over a byte stream
([#51](https://github.com/valthon/microzig/issues/51)). USB CDC on nRF52840 comes first; a UART
stream serves chips without a USB device. It runs on any chip whose `IEEE802154_Radio` passes the
check [openthread.md](openthread.md) applies to a node.

It is not a network co-processor (the stack does not run on the chip), and it does not do
multipan, Spinel over SPI, or the vendor's diagnostics commands.

## Decisions

### 1. Link set: the radio build, no Mbed TLS

OpenThread v2026.12.0 builds an RCP from four libraries. The build reads the radio
and NCP source lists from `src/core/CMakeLists.txt` and `src/ncp/CMakeLists.txt`.

| Library | Sources | Defines |
| --- | --- | --- |
| `openthread-radio` | `RADIO_COMMON_SOURCES` (`src/core/CMakeLists.txt`): instance, tasklets, timers, logging, `SubMac`, `LinkRaw`, `Radio`, AES-ECB and AES-CCM | `OPENTHREAD_RADIO=1`, FTD and MTD 0 |
| `openthread-rcp` | `src/ncp` `COMMON_SOURCES`: `ncp_base`, `ncp_base_dispatcher`, `ncp_base_radio`, `ncp_hdlc`, `ncp_spi` (empty here: its body needs `OPENTHREAD_CONFIG_NCP_SPI_ENABLE`), `changed_props_set`, `multipan_platform`, and the `dnssd`/`infra_if` stubs | `OPENTHREAD_RADIO=1`, `OPENTHREAD_CONFIG_NCP_HDLC_ENABLE=1` |
| `openthread-spinel-rcp` | `src/lib/spinel`: `spinel.c`, buffer, encoder, decoder, helper, property codec | `OPENTHREAD_SPINEL_CONFIG_OPENTHREAD_MESSAGE_ENABLE=0` |
| `openthread-hdlc` | `src/lib/hdlc/hdlc.cpp` | |

The module's `rcp` role reads these lists from the same CMake files as the node roles.
It omits the inactive `crypto/crypto_platform_psa.cpp` entry in `src/core/CMakeLists.txt:333`.
That file includes Mbed TLS and PSA headers at lines 37–38 before the provider check at line 59.
The RCP uses platform AES without fetching Mbed TLS. It links no settings, MLE, mesh code or CLI.

Mbed TLS is not linked. In a radio build `crypto_platform_mbedtls.cpp` needs Mbed TLS only for the
four AES functions; HMAC, SHA-256, HKDF and the DRBG sit under `OPENTHREAD_FTD || OPENTHREAD_MTD`
(`crypto_platform_mbedtls.cpp`), and the random manager seeds from `otPlatEntropyGet` instead of
the DRBG (`common/random.cpp`). The other `otPlatCrypto*` callers (`key_manager.cpp`,
`hkdf_sha256.cpp`) are not in `RADIO_COMMON_SOURCES`. So the RCP sets
`OPENTHREAD_CONFIG_CRYPTO_LIB` to `OPENTHREAD_CONFIG_CRYPTO_LIB_PLATFORM`, which compiles that file
out, and `crypto.zig` supplies `otPlatCryptoAesInit`, `SetKey`, `Encrypt` and `Free` over the
application's block cipher. `aes` is therefore required in the `rcp` role; in the node roles it
stays optional with Mbed TLS behind it. The CCM one-shot hook stays off (its default).

`CRYPTO_LIB_PLATFORM` has its own requirement: the four context sizes
`OPENTHREAD_CONFIG_AES_CONTEXT_SIZE`, `_HMAC_SHA256_CONTEXT_SIZE`, `_HKDF_CONTEXT_SIZE` and
`_SHA256_CONTEXT_SIZE` must be defined, or `config/crypto.h` stops the build with `#error`. The AES
context holds the 16-byte key that `crypto.zig`'s `key_storage` keeps (it refuses a smaller
context), so its size is 16. The other three size the contexts of `Sha256`, `HmacSha256` and
`HkdfSha256` (`crypto/context_size.hpp`); no source in the radio build instantiates those
classes, so each gets the same 16 bytes as a placeholder.

**What the node code would pull in.** The node roles' glue reaches code a radio build does not
have, and the `rcp` role compiles each of these out:

| Node symbol | Where | Needs | In the `rcp` role |
| --- | --- | --- | --- |
| `microzig_ot_store` | `owner.zig` `store`, called by the adapter's counter hold | `Mle::Store` (`shim.cpp`) | not referenced: the counter floor (decision 3) replaces the hold |
| `microzig_ot_frame_counter` | `owner.zig` `frame_counter`, called by `Adapter.process` when a counter was reported | `KeyManager::GetMaximumMacFrameCounter` (`shim.cpp`) | not referenced: the host sets counters through `SetMacFrameCounter`, and the floor raises them |
| `microzig_ot_counters_wrapped` | `platform.zig` `otPlatSettingsSet` | `Settings::NetworkInfo` (`shim.cpp`) | the settings functions are not compiled |
| `microzig_ot_aes_*` | `crypto.zig`, the branch taken when no `aes` is given | Mbed TLS (`shim.cpp`) | the branch is removed at compile time, since `aes` is required |
| `otPlatLogOutput` | `platform.zig` | nothing, but `ncp_base.cpp` defines it too | not compiled (decision 7) |

`shim.cpp` includes `mbedtls/aes.h`, `thread/mle.hpp` and `thread/key_manager.hpp`, so it is not
compiled in this role at all; nothing in it is needed.

**OpenThread configuration.** The role has its own core config header, not the node's. Every
option it sets, and why:

| Option | Value | Why |
| --- | --- | --- |
| `OPENTHREAD_CONFIG_THREAD_VERSION` | `OT_THREAD_VERSION_1_4` | as the node; derives the CSL transmitter option below |
| `OPENTHREAD_CONFIG_MAC_CSL_TRANSMITTER_ENABLE` | its default (on for 1.2 and later, `config/mac.h`) | the `RCP_CSL_ACCURACY` and `RCP_CSL_UNCERTAINTY` properties need it (`ncp_base_dispatcher.cpp`); the node header sets it to `OPENTHREAD_FTD`, which is 0 in a radio build, so the header is not shared |
| `OPENTHREAD_CONFIG_MAC_SOFTWARE_RETRANSMIT_ENABLE` | 1 | decision 2 |
| other `OPENTHREAD_CONFIG_MAC_SOFTWARE_*` | 0, their defaults | decision 2 |
| `OPENTHREAD_CONFIG_MLE_LINK_METRICS_SUBJECT_ENABLE` | 1 | enhanced-ACK probing (decision 2); default 0 (`config/mle.h`) |
| `OPENTHREAD_CONFIG_PLATFORM_USEC_TIMER_ENABLE` | 1 | `alarm.zig` provides the microsecond alarm, as in the node |
| `OPENTHREAD_CONFIG_CRYPTO_LIB` | `OPENTHREAD_CONFIG_CRYPTO_LIB_PLATFORM` | no Mbed TLS |
| the four `*_CONTEXT_SIZE` | 16 | above |
| `OPENTHREAD_CONFIG_LOG_OUTPUT` | `OPENTHREAD_CONFIG_LOG_OUTPUT_APP` | decision 7 |
| `OPENTHREAD_CONFIG_LOG_LEVEL` | `OT_LOG_LEVEL_WARN` | decision 7 |
| `OPENTHREAD_CONFIG_LOG_INSTANCE_AWARE_API_ENABLE` | 1 | selects `otPlatLogOutput` in `ncp_base.cpp` |
| `OPENTHREAD_CONFIG_PLATFORM_ASSERT_MANAGEMENT` | 1 | application fatal handler |

`build.zig` defines `OPENTHREAD_RADIO`, FTD, MTD and `NCP_HDLC_ENABLE`.

### 2. Capabilities: everything in the radio except retries

The RCP reports `radio caps | kSwEnabledCapabilities` (`SubMac::GetCaps`, `sub_mac.hpp`). In this
build the software set holds three capabilities (`sub_mac.hpp` `kSwEnabledCapabilities`):
transmit retries, because the role turns software retransmit on; transmit timing, because
`OT_CONFIG_MAC_TARGET_TIME_TX_ENABLE` is derived from the CSL transmitter, which is on for Thread
1.2 and later (`sub_mac.hpp`, `config/mac.h`); and sleep-to-TX, which every radio build adds.
`SubMac` does a capability in software only when the radio does not report it
(`SubMac::ShouldHandle`, `sub_mac.cpp`), so the radio's transmit timing and sleep-to-TX are the
ones used. The host refuses an RCP without `TRANSMIT_SEC`, `TRANSMIT_TIMING` (Thread 1.2 and
later), `ACK_TIMEOUT`, `TRANSMIT_RETRIES` and `CSMA_BACKOFF` (`src/posix/platform/radio.hpp`
`kRequiredRadioCaps`).

| Capability | Host needs | `radio.zig` reports | RCP source |
| --- | --- | --- | --- |
| ACK timeout, CSMA backoff, sleep-to-TX | yes, yes, no | yes | radio |
| transmit security | yes | yes | radio (key ID mode 1, and secured enhanced ACKs) |
| transmit timing | yes (Thread 1.2 and later); it sends to CSL children at their sample times | yes | radio |
| receive timing | when the host is itself a CSL receiver: its windows arrive as `SPINEL_PROP_MAC_RX_AT` | yes | radio |
| transmit retries | yes | no, by design ([openthread.md](openthread.md#4-entry-points--phases)) | `OPENTHREAD_CONFIG_MAC_SOFTWARE_RETRANSMIT_ENABLE=1`, as `ot-nrf528xx` and ESP-IDF do |
| energy scan | for channel monitoring and selection | when the radio has it | radio |
| RX-on-when-idle | no | yes for RCP | The radio keeps the host-selected idle policy, including after sleep-to-TX. The node role retains its existing behavior. |
| per-frame power, alternate short address | no | when present | radio |
| enhanced-ACK probing (link-metrics subject) | when a neighbour asks the host for it; `ot-br-posix` builds the subject into every host newer than Thread 1.1 (its `third_party/openthread/CMakeLists.txt` forces `OT_LINK_METRICS_SUBJECT`) | yes (`set_ack_probing`, through `otPlatRadioConfigureEnhAckProbing`) | radio, through `SPINEL_PROP_RCP_ENH_ACK_PROBING`, which the RCP serves only with `OPENTHREAD_CONFIG_MLE_LINK_METRICS_SUBJECT_ENABLE` (`ncp_base_radio.cpp`) |

Software TX security, TX timing, RX timing and CSMA (`OPENTHREAD_CONFIG_MAC_SOFTWARE_TX_SECURITY`,
`_TX_TIMING`, `_RX_TIMING`, `_CSMA_BACKOFF`) stay 0: they would put AES and launch timing behind
the Spinel loop, and a secured enhanced ACK cannot be built in software within the turnaround
anyway. So the RCP inherits the node's rule: a chip ships the RCP only when its radio passes
`radio.zig`'s capability check.

**Source match capacity.** The nRF52840 radio holds 16 short and 16 extended source-match
entries (`ieee802154_src_match.zig` `capacity`); `ot-nrf528xx` uses the Nordic driver's default
of 10 of each (`nrf_802154_config.h`, `NRF_802154_PENDING_SHORT_ADDRESSES` and
`_EXTENDED_ADDRESSES`). A border-router host allows 64 children (`config/mle.h`
`OPENTHREAD_CONFIG_MLE_MAX_CHILDREN` with border routing). When an add fails for lack of room
(`NoSpace`, returned as `OT_ERROR_NO_BUFS`), the host turns source matching off
(`SourceMatchController::AddEntry`), and with matching off the radio sets frame pending in every
ACK to a data request (`ieee802154_src_match.zig`). Delivery stays correct: a child whose poll
was answered with frame pending and has nothing queued gets an empty frame
(`data_poll_handler.cpp`, `indirect_sender.cpp`). The cost is radio-on time for those sleepy
children until the table has room again. During a pending fault the RCP reconciles queued source removals and clears with the
HAL before checking a new insert. It acknowledges the insert only after the HAL
accepts it. The hardware test uses fewer than 16 sleepy children.

### 3. Frame counters live on the host, with a floor on the chip

The host owns the counters: it stores them ahead in its settings (`Mle::Store`), sends them as
`SPINEL_PROP_RCP_MAC_FRAME_COUNTER`, and learns each spent one from a transmit's
`LAST_STATUS` (`headerUpdated`, key index and counter, `ncp_base_radio.cpp`
`LinkRawTransmitDone`) and from each received frame's secured-ACK counter
(`ncp_base_radio.cpp`, `mAckFrameCounter`). The node's "Stored before spent" hold, which calls
`Mle::Store` on the chip, has nothing to call in a radio build; the `rcp` role compiles it out
(decision 1).

Two host paths would make the chip reuse a counter:

- **The host restarts, the chip does not.** A restarted host sends `SPINEL_RESET_STACK`; the RCP
  runs `Radio::Init`, which installs an empty key set (`radio.cpp`, `SetMode1MacKeys` with index 0)
  and counter 0. The radio forgets every key's counter. The host then sends its stored counter,
  which covers what it heard but not what the chip spent while no host was reading.
- **Restoration.** A host built with `OT_RCP_RESTORATION_MAX_COUNT` re-sends keys and the counter it
  knows plus 1000 (`radio_spinel.cpp` `RestoreProperties`, `kFrameCounterGuard`). It rests on the
  same assumption.

The adapter records the highest spent counter for recently installed MAC key bytes.
It uses `tx_done.sent_header` and `rx.ack_security`, including events drained during
disable. Removing the trio during a reset preserves its records. Reinstalling matching key
bytes starts at least `recorded + unreported_counters` (`IEEE802154_Radio.zig`
`raise_frame_counter`). The host's `SetMacFrameCounter` can raise this floor and learns the
counter from the next transmit. The records live outside OpenThread and survive stack and
platform Spinel resets. A chip reset clears them and ends the host session (decision 5).

Twelve entries hold the previous/current/next keys of up to four recent datasets. A key
installation promotes each of its three keys and evicts the least recently installed
distinct keys if needed. A dataset switch can reset the key sequence and later reinstall the
same MAC key bytes (`key_manager.cpp` `SetNetworkKey`, `ComputeKeys` and
`SetCurrentKeySequence`). A cache miss uses the counter supplied by the host. This is the
baseline in ot-nrf528xx and ESP-IDF for all installs. The host carries its stored counter
and adds its own restoration guard (`radio_spinel.cpp` `RestoreProperties`). The bounded
history adds protection for recent keys across dataset switches and allows indefinite rotation.

And the radio stops spending while no host listens: on USB CDC, the port closing (DTR low) runs a
pseudo reset, which turns the radio off until a new host enables it (decision 4, table 3). UART
has no such signal: [open question](#open-questions).

### 4. USB CDC first, pseudo reset for stack and platform resets

On nRF52840 the transport is the existing CDC class driver. Four things follow from it:

- **Port open is a signal.** The host's open of `/dev/ttyACM*` raises DTR. The class driver
  records bit 0 of the last `SetControlLineState` request, and every DTR edge starts a new
  terminal session with its own generation (`CDC.zig` `session()`,
  [CDC ACM terminal sessions](usb-device.md#cdc-acm-terminal-sessions)). `Rcp` keeps the last
  generation it acted on, so a drop and a rise that both arrive between two looks are still
  seen as a change (table 3). A new configuration recreates the class runtime with DTR low.
- **Output waits for the host, input does not.** `ot-nrf528xx` holds output until DTR has been
  high for 10 ms (`usb-cdc-uart.c` `isPortOpened`, `USB_HOST_UART_CONFIG_DELAY_MS`), and passes
  received bytes to OpenThread as they arrive, arming the read at port open (`processReceive`, the
  `PORT_OPEN` event). The RCP does the same. It must: the host sends `RESET` right after it opens
  the port (`HdlcInterface::OpenFile`, then `SpinelDriver::Init` → `ResetCoprocessor` →
  `SendReset`, `spinel_driver.cpp`), with no wait, and a dropped `RESET` ends that host
  (`WaitResponse` times out, `HdlcInterface::HardwareReset` is not implemented, the version check
  times out and the host exits).
- **Stack and platform resets keep USB.** A chip reset re-enumerates the device, and the host's open file descriptor
  dies with it. So `otPlatReset` requests a pseudo reset: it re-initialises the OpenThread instance
  and the adapter without touching USB (`ot-nrf528xx` `OPENTHREAD_PLATFORM_USE_PSEUDO_RESET`, on
  whenever CDC is the transport, `transport-config.h`, `misc.c`). The RCP does this on every
  transport, so the counter records (decision 3) survive it. `SPINEL_RESET_STACK`, the host's
  normal reset, calls the RCP's stack reset hook through `CommandHandler_RESET`
  (`ncp_base.cpp`). `SPINEL_RESET_PLATFORM` requests the same sequence through `otPlatReset`.
  Bootloader entry is a separate command (decision 8).
- **Both resets defer teardown.** Rebuilding `NcpHdlc` inside the old decoder's call stack
  would replace the object whose methods are still running. Stack RESET also clears the
  Spinel buffer in `CommandHandler_RESET` while the old encoder may be between two chunks
  (`ncp_hdlc.cpp` `EncodeAndSend`). Platform RESET clears `sNcpInstance` after the platform
  hook returns. Both hooks record the requested reason. `process` sends the decoder one byte at
  a time and honours the request before passing further input or running radio events and
  tasklets. It discards the unread bytes from that pass.
- **No baud rate.** The host's `uart-baudrate` is ignored on CDC; full-speed bulk is the limit.

**The pseudo reset**, in `process` context and never inside an OpenThread call, in this order:

1. The transport's `abort` drops the unsent tail and any held chunk and reports no `sent` for
   them. It discards unread input buffered in the transport before the reset. One USB packet already submitted may complete because `CDC.zig` `flush` hands ownership
   to the IN endpoint. On a UART the octets already in the transmit
   FIFO may go out in the same way. Either may contain whole frames or a fragment. No other bytes
   from the old instance are sent. The new instance generates its reset status first and
   sends two opening HDLC flags. If those bytes end in an escape, the host
   consumes the first flag as escaped data and the second restores framing
   (`hdlc.cpp` `Decoder::Decode`).
2. `otInstanceFinalize` stops SubMac timers and calls platform disable. RCP disable seals
   publication, stops any staged or active operation and cancels receive windows
   (`IEEE802154_Radio.zig` `disable`, `receive_at`). Saved events are drained for counters
   without reporting their callbacks to the retiring instance.
3. The adapter clears session settings such as enhanced ACK probes and alternate short address.
   Its shadow is disabled and the counter records stay.
4. `otInstanceInitSingle`, `otInstanceResetRadioStack`, and `otNcpHdlcInit`. In the pinned
   release, constructing `Radio` (`radio.hpp`) does not invoke `Radio::Init`, so the platform
   calls the stack reset API on the fresh instance. `Radio::Init` resets addresses, empties the
   key set and supplies counter 0. The adapter keeps its records and leaves the radio disabled.
   The new `NcpBase` queues an unsolicited
   `LAST_STATUS` reset (`ncp_base.cpp`, `RESET_UNKNOWN` resolved through
   `otPlatGetResetReason`). Stack RESET reports `POWER_ON`. Platform RESET, a DTR drop, and a
   session change report `SOFTWARE`. The status after a chip start carries `Init.reset_reason`,
   which the application reads from the chip's reset flags, so the host's log tells a watchdog or
   a fault from a power-on. Until the first settle time has passed, every reset keeps that reason:
   a session change (USB configures after boot), a DTR drop and the RESET with which a host
   starts, whose reply is then the first status it reads. The host accepts any reset status as
   that reply (`spinel_driver.cpp` `HandleInitialFrame`). The first tasklet
   batch queues this status and the second hands the encoded chunk to the transport or holds it
   for DTR. Both run before another command can queue a higher-priority reply.

After it, OpenThread knows no state the radio does not have: `SubMac` is new and disabled, its
timers and timed-receive windows are gone, and the radio is off. Only a host command enables it
again.

The UART path (decision 6) uses the same transport contract.
The boot status also starts with two HDLC flags so a host that keeps a UART open across a
chip reset can recover from the old partial frame.

### 5. The host session

| Host event | What the RCP sees | What follows |
| --- | --- | --- |
| `otbr-agent` or `ot-daemon` starts | DTR high, then `RESET` (stack) at once | `RESET` goes to OpenThread during the settle time; its reply is held until the settle time ends. `Radio::Init`, `LAST_STATUS` `RESET_POWER_ON` (for the first host after a chip start the chip's reason), then capability, version and API queries, then keys and counters |
| it starts with radio URL `no-reset` | DTR high, no `RESET` | the host waits for an unsolicited reset status (`SpinelDriver::WaitResponse` ends only when the coprocessor is ready, set by a `LAST_STATUS` reset, `spinel_driver.cpp`); on CDC the pseudo reset at the last DTR drop, or at boot, queued one, and it is sent when the settle time ends. On UART the phase is `open` from boot, so the boot status went out before any host listened, and a `no-reset` host started later times out, as with other UART RCPs: `no-reset` on UART assumes the host resets the chip another way |
| it stops or crashes | DTR low. The kernel source agrees: the host sets `HUPCL` (`hdlc_interface.cpp` `OpenFile`), Linux lowers DTR on last close when `HUPCL` is set (`tty_port.c` `tty_port_shutdown_locked`), and `cdc-acm` sends that as `SET_CONTROL_LINE_STATE` (`cdc-acm.c` `acm_port_dtr_rts`); the hardware run confirms it | pseudo reset (decision 4), radio off, output held, input dropped, counter records kept |
| it restarts faster than `process` looks | a terminal change seen, DTR high now | the same pseudo reset, then the settle time (table 3) |
| the host suspends the bus with the port open | nothing the class sees ([usb-device.md](usb-device.md): suspend has no portable class callback) | phase unchanged. On resume Linux resubmits its URBs and does not resend `SET_CONTROL_LINE_STATE` (`cdc-acm.c` `acm_resume`), so a DTR level kept through suspend is the right one. A resume that needs a reset hangs up the tty (`acm_reset_resume`), and the bus reset closes the session (table 3) |
| chip resets (power, watchdog, fault) | on CDC the device leaves the bus; on UART nothing | on CDC the host's read ends ("RCP device disconnected (EOF)", `hdlc_interface.cpp` `Read`) and it exits. On UART the host sees an unsolicited reset status with the chip's reset reason, or a timeout; with the default restoration count of 0 it exits (`DieNow`) (`radio_spinel.cpp` `HandleRcpUnexpectedReset`, `HandleRcpTimeout`). Either way its service manager restarts it |
| host and RCP from different releases | `PROTOCOL_VERSION`, `RCP_API_VERSION`, `RCP_MIN_HOST_API_VERSION` | the host exits unless the Spinel major and minor match and the API versions overlap (`spinel_driver.cpp`, `radio_spinel.cpp`) |

A fresh host can get two reset statuses: the held one from the last pseudo reset and the reply to
its `RESET`. Before the host enables the radio, each only marks the coprocessor ready
(`radio_spinel.cpp`, the reset branch of `LAST_STATUS` when not enabled; `spinel_driver.cpp`
`HandleInitialFrame`), so the second is harmless.

**RCP API version.** OpenThread v2026.12.0 defines `SPINEL_RCP_API_VERSION` 12 and
`SPINEL_MIN_HOST_SUPPORTED_RCP_API_VERSION` 4 (`spinel.h`). `ot-br-posix` v2026.12.0 builds its
host from an OpenThread whose `spinel.h` has the same values. The RCP is built from the module's
pinned OpenThread, so it moves with the host release it is tested against.

### 6. UART path

For chips without a USB device, or where the USB port is the console: a UART stream at 460800 baud
(ESP-IDF's `ot_rcp` default) with RTS/CTS where the board routes them. Without flow control an
overrun can corrupt a frame. The decoder checks its CRC (`ncp_hdlc.cpp` `HandleError`), and a
lost host command ends in a host timeout. The XIAO board exports only TX and RX
(`xiao_nrf52840_sense.zig` `uart_tx`, `uart_rx`). Two 512-byte EasyDMA buffers alternate through
the `ENDRX_STARTRX` shortcut. After `RXSTARTED` releases the double-buffered pointer, the
foreground drains the completed buffer into a 2 KiB ring and arms its pointer for reuse.
The DMA handoff itself needs no foreground call (nRF52840 Product Specification v1.11,
UARTE, EasyDMA, Reception and the `SHORTS`, `RXSTARTED`, and `ENDRX` register descriptions).
At 460800 baud with 8N1, the next buffer fills in 11.11 ms. The worst-case blocking
`PHY_RSSI` path in `radio.zig` `otPlatRadioGetRssi` takes 1 ms. UART delivery stops at the
first HDLC delimiter in each `process()` pass, so back-to-back RSSI commands cannot multiply
that wait in one pass. This leaves about 10.1 ms for the rest of the pass and IRQ service.
The total poll-to-poll latency must stay below 11.11 ms and has yet to be measured on the board.
After a receive gap the transport stops and flushes in the same foreground poll to publish
a short receive. Without flow control a new burst racing that idle stop is subject to the
UARTE FIFO limit. A host that sends commands faster than the RCP can process them can also fill
the software ring.
Before `FLUSHRX` it clears `RXSTARTED` and `ENDRX`. After `ENDRX`, it consumes
`RXD.AMOUNT` only if `RXSTARTED` was raised. An empty FIFO can leave the old amount
latched (nrfx `nrfx_uarte.c` `rx_flush`).
Select the example with `-Dexample=openthread_rcp`. Add `-Drcp-uart=true` for UARTE. ESP32-C6 and H2 can also use USB Serial/JTAG, whose port-open visibility differs by
chip ([usb_serial_jtag_logger.md](usb_serial_jtag_logger.md)).

### 7. Logging goes to Spinel

A byte on the transport that is not HDLC corrupts the host's next frame, so nothing else writes to
it. The `rcp` role sets `OPENTHREAD_CONFIG_LOG_OUTPUT` to `OPENTHREAD_CONFIG_LOG_OUTPUT_APP`:
`ncp_base` then provides `otPlatLogOutput` and sends each line as `SPINEL_PROP_STREAM_LOG` with its
level and a timestamp, and advertises `SPINEL_CAP_OPENTHREAD_LOG_METADATA`, which makes the host
print them (`ncp_base.cpp` `NcpBase::Log` and the capability list, `radio_spinel.cpp`). A line is
dropped while responses are queued, and a `NOMEM` status is queued in its place. Spinel selects
queued responses ahead of logs (`spinel_encoder.cpp` `BeginFrame`,
`spinel_buffer.cpp` `OutFrameBegin`). An already-submitted HDLC chunk must finish before the
next chunk can carry a response (`ncp_hdlc.cpp` `EncodeAndSend`, `HandleHdlcSendDone`). `platform.zig`'s `otPlatLogOutput` is compiled out in this role. The level is
`WARN`.

The example's `std.log` hands each formatted line to the same stream, under one rule: only from
`process`, between OpenThread calls, never from inside an `otPlat*` callback, an `NcpBase` handler
or an interrupt. `NcpBase::Log` starts a Spinel frame, and starting a frame discards any frame
still being written (`spinel_buffer.cpp` `InFrameBegin`), so a line written while `NcpBase` is
encoding a response would destroy that response. Both platform and application logging enqueue
lines in the same small ring. A full ring drops lines. `process` drains one line when the
transport is idle and no tasklets are pending. It runs the HDLC tasklet immediately because
`NcpHdlc::EncodeAndSend` resumes a partially encoded frame before starting another one.

### 8. Optional bootloader reset

The RCP enables `OPENTHREAD_CONFIG_PLATFORM_BOOTLOADER_MODE_ENABLE`. It advertises
`SPINEL_CAP_RCP_RESET_TO_BOOTLOADER` only when the application supplies
`Rcp.Init.bootloader`. Without a hook, or with the config macro disabled,
`SPINEL_RESET_BOOTLOADER` returns `LAST_STATUS/UNIMPLEMENTED` and the Spinel session continues.
An untagged request emits that error as a notification, as required by the RESET
contract in `spinel.h`. The RCP registers the status in `ChangedPropsSet` and
posts its tasklet so the notification can wait for output buffer space.

The RCP stops reading commands when it accepts a bootloader reset. For a nonzero
transaction ID, it queues `LAST_STATUS/OK` behind earlier responses. The stock host
sends this command with transaction ID zero and expects no success reply
(OpenThread v2026.12.0 `spinel_driver.cpp`, `SpinelDriver::SendReset`).
Once the transport confirms completion of the queued HDLC output, `Rcp.process`
quiesces the radio and invokes the hook. A DTR drop or transport session change
before completion cancels the request. The XIAO uses the same
`board.reboot_to_bootloader` UF2 entry point as the `uf2` command in `usb_cdc.zig`,
for either CDC or UARTE. A board hook that returns leaves the RCP quiescent.

## Code map

In `modules/openthread/`:

- `build.zig` defines `Role.rcp` and selects `CRYPTO_LIB_PLATFORM`. It reads the source
  lists from `src/core/CMakeLists.txt`, `src/ncp/CMakeLists.txt`, and
  `src/lib/spinel/CMakeLists.txt`.
  The RCP links against platform AES. The `check` step links on Thumb and RV32.
  A Linux-only `test-rcp-host` step builds the host integration test (test plan).
- `include/openthread-core-microzig-rcp-config.h`: the options in decision 1's table.
- `src/rcp.zig:Rcp`: lifecycle, `process`, the host-session phases (table 1), the transport
  contract and HDLC glue (`otNcpHdlcInit`, `otNcpHdlcReceive`, `otNcpHdlcSendDone`), stack
  and pseudo resets, `otPlatReset`, `otPlatGetResetReason`, `otPlatTimeGet`, and the log ring.
- `src/rcp.cpp` checks whether SubMac owns the transmit buffer before the Spinel decoder
  writes into it, and checks the host's sleep state before the log ring drains.
- `test/rcp_tests.zig` scripts the transport over `test/sim.zig`. `test/rcp_hdlc.cpp` decodes
  the reset transcripts through OpenThread HDLC. `test/rcp_host.zig` and `test/rcp_host.py`
  run the Linux PTY integration.
- `src/radio.zig:Adapter`: shared; the `rcp` role swaps the hold and the counter-report raise for
  the counter floor, and adds the forced `reset` the pseudo reset uses.
- `src/alarm.zig` and `src/crypto.zig` are shared. The RCP uses platform AES without the
  Mbed TLS branch. Node settings and logging exports stay in `src/platform.zig`.
- `include/microzig-openthread-rcp.h` exposes the additional LinkRaw and NCP entry points only
  to the RCP role.

`core/src/core/usb/drivers/CDC.zig` reports the terminal session (DTR level, generation and
IN idleness). The XIAO example and CDC transport live in `examples/nordic/nrf5x/src/openthread_rcp.zig`.
Its UARTE transport and DMA register fixture live in
`examples/nordic/nrf5x/src/openthread_rcp_uart.zig`. The graceful sleep hook is in
`port/nordic/nrf5x/src/hal/radio/ieee802154.zig`.

```zig
var rcp: openthread.Rcp = undefined;
try rcp.init(.{
    .radio = radio, .clock = clock, .entropy = fill_random, .eui64 = eui64, .aes = encrypt_block,
    .sleep_after_receive = sleep_after_receive, .receive_after_exchange = receive_after_exchange,
    .transmit_with_poll_response = transmit_with_poll_response,
    .receive_intent_channel = receive_intent_channel, .recover_fault_receive = recover_fault_receive,
    .is_quarantined = is_quarantined,
    .transport = cdc_transport, .reset_reason = reset_reason, .fatal = reset, .bootloader = enter_bootloader,
});
while (true) rcp.process(); // polls USB, radio events, alarms and tasklets
```

The transport contract is local to the module, not a `drivers/src/base/` interface:

| Call | Meaning |
| --- | --- |
| `poll()` | Service the transport before reading its session and DTR state. |
| `send(bytes)` | take the slice until `sent` reports it or `abort` releases it. The slice is normally OpenThread's HDLC buffer. The first chunk after reset uses RCP-owned storage for the extra delimiter. |
| `sent()` | the whole slice has left. On CDC only while `session()` is eligible and transmit-idle: bytes a closed session dropped were not sent |
| `abort()` | forget the slice in flight and discard unread input. No `sent` follows for the slice. Called by pseudo reset and deinitialization. |
| `receive(buf) usize` | bytes from the host since the last call, never more than `buf` |
| `dtr()`, `terminal()` | the DTR level and the terminal session generation (decision 4): on CDC `session().dtr` and `session().generation`; on UART `true` and constant |
| `session()` | a value that changes when the port's runtime is replaced (bus reset, new configuration): on CDC the controller's `get_configuration_generation()`; on UART constant |

For CDC the transport writes the slice packet by packet through `CDC.write` and `flush` across
`process` calls. At a DTR edge, bus reset or configuration change CDC has already retired the
session's data ([CDC ACM terminal sessions](usb-device.md#cdc-acm-terminal-sessions)), and
`abort` stops writing the rest. A pseudo reset without a boundary, such as the host's Spinel
RESET, also makes `abort` drop the CDC read buffer, any reported OUT packet, and the packet
still in the Nordic USBD endpoint before the new instance can decode bytes. UART `abort` discards queued input and restarts RX DMA on pseudo reset.

Before admitting staged TX or energy scan, the RCP applies the latest queued Receive so the
HAL can restore that channel after the temporary operation. This also covers CCA within TX.
Nordic Enable makes the radio available without arming RX or requesting a coexistence slot.
Policy writes while disabled update settings without creating receive intent. A subsequent
Receive can arm RX under the configured idle policy.

### Clocks

Two clocks run in the RCP, and each value comes from exactly one:

| Value | Clock |
| --- | --- |
| frame timestamps (received frames, transmit start), `otPlatRadioGetNow` | the radio's `now_us` (`radio.zig`; `IEEE802154_Radio.zig`: "shared by all frame timestamps") |
| `otPlatTimeGet` | the radio's `now_us`. The `rcp` role defines it; OpenThread's weak default returns `UINT64_MAX` (`radio_platform.cpp`) |
| `SPINEL_PROP_RCP_TIMESTAMP` | `otLinkRawGetRadioTime`, which is `otPlatTimeGet` (`link_raw_api.cpp`, `ncp_base_radio.cpp`), so the radio's `now_us` |
| timed transmit base and delay, `SPINEL_PROP_MAC_RX_AT` start | the radio's `now_us`, as the host computes them from the timestamp offset |
| `otPlatAlarmMilliGetNow`, `otPlatAlarmMicroGetNow`; `SubMac`'s timers; the settle time | the `ClockDevice` passed as `.clock` (`alarm.zig`, `Owner.now_us`) |
| Spinel log timestamps | `otPlatAlarmMilliGetNow` plus the host-set base (`ncp_base.cpp` `NcpBase::Log`) |

Where OpenThread times radio work from an alarm, it converts radio time to alarm time through a
reference read from both clocks at once (`sub_mac.cpp` `NextRadioFireTime::ScheduleTimer`), so the
two clocks need the same rate, not the same epoch. In this role neither path runs: the radio
reports transmit and receive timing, so `SubMac` hands timed operations straight to it.

## Invariants

- **Opt-in.** The `rcp` role and its example are built only when asked for; other images gain no
  code, symbol or fetch (`scripts/image_compare.sh`), and an RCP image fetches no Mbed TLS.
- **One writer on the wire.** Only the HDLC encoder writes to the transport.
- **Whole chunks.** `ncp_hdlc.cpp` asserts the send callback takes the whole chunk. The transport
  keeps the slice and never copies it partially; the next chunk starts only after
  `otNcpHdlcSendDone`. A pseudo reset aborts the slice before the new `NcpHdlc` exists, so no
  `sent` of the old instance reaches the new one.
- **Callbacks only from `process`.** As in the node: `otNcpHdlcReceive`, `otNcpHdlcSendDone` and
  every radio callback run from `process`, never from the USB or radio interrupt.
- **Counter floor.** A key the radio held before gets no counter at or below one it reported,
  across stack resets, pseudo resets and host restarts.
- **No air while unheard.** With CDC, from the `process` pass that sees a DTR drop until a host
  enables the radio again, the radio is disabled: it neither receives nor sends, ACKs included.
- **No hidden radio state.** The radio is only in a state OpenThread last set, or disabled
  together with a new OpenThread instance that believes it is disabled.
- **Same release as the host.** The Spinel version and RCP API come from the pinned OpenThread; a
  version bump is tested against the matching `ot-br-posix` release.

## Design tables

The radio below the adapter keeps the node's tables ([openthread.md](openthread.md#design-tables));
these cover the host session and the transport.

### 1. Phases

| Phase | Transport | Radio | Entered by | Left by | Owner of the transition |
| --- | --- | --- | --- | --- | --- |
| `closed` | output held; input dropped | disabled from the pseudo reset on; OpenThread calls only `Radio::Init`'s setters | boot, DTR drop with DTR low, session change | DTR high | `process` |
| `settling` | output held; input to OpenThread | as the host commands | DTR high in `closed`, DTR drop with DTR high now | 10 ms of DTR high; DTR drop; session change | `process` |
| `open` | HDLC both ways | as the host commands | settle time ends | DTR drop; session change | `process` |

On UART the phase is `open` from boot. Both RESET commands request the pseudo reset. It runs
as soon as the `otNcpHdlcReceive` call returns, before further input, radio events or tasklets.

### 2. Ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| DTR level, terminal generation | CDC class, in the USB poll that `process` runs | `process` | none: one context |
| last terminal and session acted on | `process` | `process` | none |
| settle start | `process`, on entering `settling` | `process` | none |
| HDLC chunk | OpenThread encodes the chunk. The RCP owns storage for the first chunk after initialization or reset so it can prepend a delimiter. | Transport borrows the slice from `send` until `sent` or `abort`. | Phase changes can hold the slice. Pseudo reset and deinitialization call `abort`. |
| received bytes | transport | `otNcpHdlcReceive` in `process` | copied by the decoder |
| counter records | adapter, from radio events, including those drained in a forced reset | adapter, at `SetMacKey` | none; survive instance re-init |
| log ring | `std.log` in the example | `process` | none: one context |
| pseudo reset request | `otPlatReset` | `process`, after OpenThread returns | none: one context |
| adapter shadow, phase | as in the node | as in the node | none |

### 3. Events × phases

Each `process` pass polls USB first, then reads the events below in this order: session change,
terminal change, DTR level, settle time, host bytes (one at a time; a pseudo reset requested by one
runs there and ends the pass), radio events, tasklets.

| Event | `closed` | `settling` | `open` | Cleared |
| --- | --- | --- | --- | --- |
| session change (bus reset, new configuration; the runtime is recreated with DTR low) | pseudo reset; stay | pseudo reset; to `closed` | pseudo reset; to `closed` | last session value stored after the reset |
| terminal changed, DTR low now | none: stay | pseudo reset; to `closed` | pseudo reset; to `closed` | last terminal stored after the reset |
| terminal changed, DTR high now (a drop and a rise latched between two passes in `settling` or `open`) | none: to `settling` as for DTR high | pseudo reset; restart the settle time | pseudo reset; to `settling` | as above |
| DTR high, same terminal | to `settling`, settle time starts | none | none | a level, not latched |
| settle time elapsed | n/a | to `open`; a held chunk goes to `send` | n/a | settle start dropped on leaving `settling` |
| host bytes | dropped | `otNcpHdlcReceive` | `otNcpHdlcReceive` | consumed by `receive` |
| HDLC chunk ready (send callback) | held | held | `send` | the chunk, at `otNcpHdlcSendDone` or `abort` |
| chunk sent | n/a: nothing is sent | n/a | `otNcpHdlcSendDone` | by the transport when it reports it |
| framing error | n/a: input dropped | frame dropped by the decoder, counted, logged on Spinel | same | by the decoder |
| `RESET` stack | n/a: input dropped | Pseudo reset after the decoder returns. Abort the old chunk, disable the radio, and send `RESET_POWER_ON`, or the chip's reason in the first settle time, from the new HDLC encoder. Transport phase unchanged. | same | request cleared when the pseudo reset starts |
| `otPlatReset` (`RESET` platform) | n/a: input dropped | Pseudo reset before more input, radio events or tasklets run. Abort discards old unsent bytes. A submitted USB packet may complete. The first new frame is the reset status, with two opening flags as for stack RESET and DTR resets. Transport phase unchanged. | same | request cleared when the pseudo reset starts |
| `RESET` bootloader | n/a: input dropped | With a hook, queue any tagged reply and wait for the transport to open and drain before entering the bootloader. Without a hook, return `UNIMPLEMENTED`. | same, with no settle delay | DTR drop or session change cancels a pending entry |
| radio events | only events saved before the forced disable: drained, counters recorded | to the adapter and `LinkRaw`, as the node's table 3 | same | as the node's table 3 |
| USB suspend, resume | none | none | none | n/a: the class sees neither |

Holding output in `closed` keeps the reset status the pseudo reset queued, which a host started
with `no-reset` needs (decision 5). A held chunk from before a later DTR drop is aborted by that
drop's pseudo reset, so a host never receives output from an instance older than its own session's.
A `closed` RCP has already reset for the terminal that ended, or has not spoken since boot, and
has dropped all input since. A terminal change seen in `closed`, including a whole terminal
session that opened and closed between two passes, therefore needs no further reset: the next
host still receives nothing older than its own session, and the queued reset status keeps the
reason of the reset that produced it. Spinel gives that host nothing more to expect. The host
that opened and closed unseen cannot receive anything, because its session has ended, and its
input never reached the RCP. `PROP_LAST_STATUS` is "emitted automatically at NCP startup with a
value indicating the reset reason", and a host that sends `CMD_RESET` waits for the
`STATUS_RESET_SOFTWARE` its own reset produces (OpenThread v2026.12.0,
`src/lib/spinel/spinel.h`, `SPINEL_PROP_LAST_STATUS` and `SPINEL_CMD_RESET`). A host's
`SpinelDriver` accepts any status from `STATUS_RESET__BEGIN` to `STATUS_RESET__END` as the
co-processor being ready (`src/lib/spinel/spinel_driver.cpp`, `HandleInitialFrame`), so the
held status serves the next host whatever its reason.

### 4. Entry points × phases

| Call | `closed` | `settling` | `open` |
| --- | --- | --- | --- |
| `Rcp.process` | run | run | run |
| send callback (from the HDLC tasklet) | store, hold | store, hold | `send` |
| stack reset wrapper | n/a: input dropped | request a pseudo reset with `POWER_ON` status | same |
| `otPlatReset` | unreachable: input dropped | record the request; return | same |
| `otPlatResetToBootloader` | unreachable: input dropped | record entry request if the board has a hook | same |
| `otPlatRadio*` setters from `Radio::Init` (addresses, keys, counter, promiscuous) | run, radio disabled | as the node's table 4 | same |
| `otPlatRadioEnable`, `Receive`, `ReceiveAt`, `Transmit`, `EnergyScan` | unreachable: only a host command calls them, and input is dropped | as the node's table 4 | same |
| `otPlatRadioSleep` | disable teardown may call it | Sleep an idle radio now. During TX, retry or scan, disable idle RX and sleep after the last completion. | same |
| `otPlatRadioDisable` | safe on the disabled radio | Cancel pending and active work, seal radio publication, and drain counters. | same |
| `otPlatTimeGet`, `otPlatRadioGetNow` | run (radio clock) | run | run |
| `std.log` | ring; drained by `process` | same | same |

The RCP checks both the SubMac busy state and the adapter phase before
`HandlePropertySet_SPINEL_PROP_STREAM_RAW` decodes into the transmit buffer
(`ncp_base_radio.cpp`). SubMac can retain a retry while the adapter is idle, and a new command
cannot borrow the buffer until both layers are ready. `PHY_ENABLED=false` goes through
`LinkRaw::SetReceiveDone` and `SubMac::Disable`, which calls Sleep and then Disable. Sleep returns
success as in `ot-nrf528xx` `radio.c`. Disable stops work before LinkRaw drops its callbacks.

`SubMac::HandleTransmitDone` and `HandleEnergyScanDone` (`sub_mac.cpp`) both enter logical
receive on completion. With RX-on-when-idle enabled, TX requests return to radio receive before
publication, including same-channel sleep-to-TX. Energy scan completion reapplies receive if
needed. A deferred sleep request takes effect only after SubMac has finished retrying or scanning.

#### Radio platform contract

The results below use OpenThread v2026.12.0 `include/openthread/platform/radio.h`
(`otPlatRadioSleep`, `otPlatRadioReceive`, `otPlatRadioReceiveAt`,
`otPlatRadioTransmit`, `otPlatRadioDisable`, `otPlatRadioEnergyScan`).
`NONE`, `BUSY`, `INVALID_ARGS` and `INVALID_STATE` are the corresponding `otError` results.
The adapter's idle phases describe the underlying idle policy. A one-shot or timed
window can be receiving while that policy is off.
Receive and ReceiveAt reject channels outside 11–26 before changing receive intent.
Transmit reports a rejected request through its terminal callback because SubMac expects
platform admission to return success. A rejected transmit keeps the last accepted channel
and idle state. The synthetic terminal also suppresses the post-TX Receive that
`SubMac::HandleTransmitDone` would issue for an alternate channel.

| Call | Disabled | Sleep or Receive, no exchange | Receiving a frame or sending its ACK | Scheduled or active timed RX | Staged or active TX, including retry | Staged or active scan | Pending fault |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Sleep | NONE for idempotent RCP teardown | NONE, retire continuous or one-shot listening even with RX-on-when-idle false | NONE, finish RX and its ACK, publish the result, then sleep | NONE, keep the schedule and live window | NONE for RCP LinkRaw and teardown, defer until terminal TX | NONE, defer until scan completion | NONE, record sleep intent and drain the fault in process |
| Receive | INVALID_STATE | NONE, listen on the latest channel requested through `otPlatRadioReceive`, including calls from SubMac | NONE, finish the exchange and apply the latest accepted Receive. A newer Receive replaces any pending channel change or poll renewal | NONE, ordinary receive takes precedence over the window | INVALID_STATE during hardware TX. Between attempts, a successful SubMac Receive supersedes earlier receive intent. A deferred raw sleep keeps the transaction quiet | INVALID_STATE | An accepted Receive in an idle phase supersedes the saved receive intent. Without a later Receive, restore the saved intent |
| ReceiveAt | INVALID_STATE | NONE, register window | NONE, leave current exchange running | NONE, replace pending window and keep ongoing exchanges until completion | NONE, register without canceling TX | NONE, register without canceling scan | Never reboot. A rejected schedule returns an error |
| Transmit | INVALID_STATE | NONE, stage TX, restore receive on completion when the idle policy calls for it | NONE, let the exchange finish before starting staged TX | NONE, TX takes precedence and timed RX can resume | INVALID_STATE, preserve the existing buffer | INVALID_STATE | Stage if idle and resolve through process recovery or an abort callback |
| Disable | NONE | NONE after Sleep, seal publication and turn off | NONE after Sleep, cancel and suppress callbacks | NONE after Sleep, cancel the window | NONE after Sleep, cancel and release the buffer without callbacks | NONE after Sleep, cancel without callback | NONE, drain counters and fault without re-enabling |
| EnergyScan | INVALID_STATE | NONE, stage scan and restore idle policy on completion | NONE, defer scan until exchange is safe | NONE, scan takes precedence over listening | BUSY | BUSY | Stage if idle and resolve through process recovery or a failed scan callback |

OpenThread v2026.12.0 `include/openthread/platform/radio.h` (`otPlatRadioReceive`)
requires a channel change to take effect as soon as the current exchange permits.
A successful Receive from a host command, `SubMac::HandleTransmitDone`'s alternate
post-TX channel, or `SubMac::StartTimerForBackoff` supersedes an older deferred
Receive by the same rule. A same-channel Receive on an active arm leaves that arm
in place and cancels a pending retune. When receive-after is enabled, an RCP
TX that ends before going on air preserves the receive channel and request
that were live at submission. This applies to a timed miss, busy CCA, launch
rejection or abort at grant loss. Sleep retires that intent even when the
radio retains its last channel and configured idle-RX policy. With a dormant
or absent intent the RCP falls back to the TX channel. Node TX also selects
the TX channel, including during the active-scan dwell after busy CCA.
The poll-promoted receive rule below still applies.
A later explicit Receive, including a SubMac retune after completion, still
supersedes the retained intent. A recoverable fault restores its snapshot of
the latest accepted intent, and quarantine seals the radio without arming RX.

The host call sites are the `MAC_RAW_STREAM_ENABLED` and `PHY_CHAN` handlers in
`ncp_base.cpp` and the raw transmit,
timed RX, energy scan and `PHY_ENABLED` handlers. RCP validates the packed channel
before narrowing it and keeps the previous channel if admission fails.
`link_raw_api.cpp`'s `otLinkRawSleep` calls
`Radio::Sleep` directly. The RCP routes that call through its raw sleep hook to distinguish
explicit sleep from a SubMac backoff with idle RX disabled. Both leave the SubMac state and
timer intact.
`LinkRaw::SetReceiveDone` (`link_raw.cpp`) calls `SubMac::Disable`
before clearing callbacks.

| SubMac state at call | Reachable calls and required effect |
| --- | --- |
| `kStateDisabled` | `Radio::Init` checks whether the radio is enabled before calling Sleep and Disable. Host radio commands require LinkRaw enabled. An already disabled platform tolerates repeated teardown. |
| `kStateSleep`, `kStateReceive` | Explicit LinkRaw Receive and Sleep supersede idle intent. With RX-on-when-idle false, `SubMac::Sleep` skips platform Sleep, but explicit LinkRaw Sleep still calls it and retires any armed one-shot. Begin TX and scan are allowed. |
| `kStateCsmaBackoff`, `kStateDelayBeforeRetx` | `SubMac::StartCsmaBackoff` and `HandleTimer` retain the TX buffer across attempts. LinkRaw Sleep suppresses continuous RX and leaves the retry timer intact. Retry-internal Receive must preserve the pending sleep. A new STREAM_RAW cannot access the buffer. PHY disable and either reset cancel the operation. |
| `kStateTransmit` | `BeginTransmit` asserts the platform accepts TX. `HandleTransmitDone` may retry or enter Receive before the terminal callback. LinkRaw Sleep defers until the original transaction completes. PHY disable and reset cancel. |
| `kStateEnergyScan` | `HandleEnergyScanDone` enters Receive before notifying LinkRaw. LinkRaw Sleep defers until the scan ends. PHY disable and reset cancel. |
| Timed RX | In platform-offload mode, `ReceiveAt` owns the timed window below SubMac. Sleep preserves it and Disable cancels it. |

Ordinary Sleep never invokes the HAL's stop operation. PHY disable and either reset
are cancellation boundaries. The Nordic HAL completes a frame and ACK already in
progress and leaves timed RX scheduled. Explicit Sleep closes a data-poll response
window even if no frame has started. It also revokes the in-flight TX's permission
to open a new window when its ACK indicates Frame Pending. A staged attempt or retry
inherits the pending raw Sleep at HAL admission. Sender ACK reception still completes
the TX. Automatic RX after TX and retuning after an exchange use the remaining
ordinary receive intent. The timed receiver keeps explicitly scheduled windows. Between Nordic coexistence
grants, the scheduler derives its idle continuation from the remaining receive
intent. A retired poll alone leaves no receive continuation or slot request.
RX-on-when-idle closes ordinary listening on
the true-to-false transition. Repeated writes preserve a separately armed one-shot.
Process handles hardware faults and preserves the reset or command response and the
counter history. A later accepted platform Receive takes precedence over the HAL's
fault snapshot. A TX fallback alone never replaces that snapshot. Nordic coexistence
hardware faults quarantine the radio (`ieee802154.zig` `enter_fault`). The RCP reports a
radio error over Spinel and refuses new radio operations while the radio is quarantined.
For a raw TX already accepted by LinkRaw, each SubMac attempt completes through
`otPlatRadioTxDone` with `OT_ERROR_ABORT`, including an attempt admitted by the HAL
or waiting in retry backoff or CSMA. Retries complete in foreground without reaching the
radio. The final attempt queues one error reply for the original Spinel transaction before
the LinkRaw callbacks are cleared. A transport or stack reset still retires its old session
and its outstanding replies.
Quarantine persists across Spinel resets and transport session changes. A scan rejected
before acknowledgement gets a tagged error. An acknowledged scan completes with invalid
RSSI and scan-idle notifications on TID zero, as in `ncp_base_radio.cpp`
`LinkRawEnergyScanDone`. Losing a grant preserves the accepted continuation.
The Nordic HAL keeps ordinary RX intent in one tagged value for no receive, a
one-shot, or continuous receive, with the selected channel. An explicit Receive
accepted during a poll window can retain one deferred channel. On fault, that
deferred request takes precedence over an older ordinary receive. Recovery saves and
restores the selected channel and whether a poll-promoted receive is still owed.
Poll expiry, untimed or timed TX, energy scan, and CCA promote an unconsumed deferred
Receive to ordinary listening when they retire the poll window. Its channel takes
precedence over the TX return channel until a valid frame fulfills the request.
With idle RX on, listening then continues on that channel until a later operation
selects another. A timed miss rebinds the poll arm to its new owner even when the
frequency stays the same. The node and RCP use the same HAL rules.

The RCP checks the HAL's selected channel at TX and scan completion. A policy write
during staging updates receive-after at admission. If admission fails, the adapter
restores the prior idle phase and applies the enabled idle policy on the existing
receive channel without reissuing Receive.

The RCP binds the Nordic `receive_after_exchange` hook. It uses the HAL's retained
RX handoff for frames owned on the old channel and applies a new target after any
automatic ACK. Node firmware keeps the existing `IEEE802154_Radio.receive` entry
point and its synchronous cross-channel stop. Both paths keep an already active
ordinary receive on the same channel without renewing the one-shot. If Sleep
or an idle-policy change cleared the intent while a frame still owns the arm,
same-channel Receive restores the arm's request. A valid frame consumes it.
A driver that cannot tell which frame is in progress may start that Receive afresh and listen for
one more frame ([EFR32MG24](efr32-openthread.md#which-frame-satisfies-a-request)).
CRC failure or address filtering leaves it armed for the next frame.

`ncp_base_radio.cpp`'s `LinkRawEnergyScanDone` explicitly requests Receive on the
original channel. With idle RX off this is a one-shot receive. A raw sleep deferred
through the scan suppresses this receive, while an earlier scheduled window is retained.

### 5. Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Host waits for a response | 2000 ms | `spinel_driver.hpp` `kMaxWaitTime` | longest `process` gap the host survives |
| Host's first command after open | at once; no wait | `spinel_driver.cpp` `Init` → `ResetCoprocessor` | input is passed through during the settle time |
| Host waits for a transmit's result | 5 s | `OPENTHREAD_SPINEL_CONFIG_RCP_TX_WAIT_TIME_SECS` | a `LAST_STATUS` that never comes kills the host session |
| Settle after DTR | 10 ms | `ot-nrf528xx` `USB_HOST_UART_CONFIG_DELAY_MS` | `settling`, output only |
| DTR drop to radio off | one `process` pass | table 3 | "No air while unheard" |
| Host time sync | every 60 s | `OPENTHREAD_SPINEL_CONFIG_RCP_TIME_SYNC_INTERVAL` | offset of the radio's `now_us` to host time |
| CSL request ahead | 2000 µs | `OPENTHREAD_CONFIG_MAC_CSL_REQUEST_AHEAD_US` (`config/mac.h`) | host sends a CSL frame early by this plus bus latency |
| Bus latency | radio URL `bus-latency` | `src/posix/platform/radio_url.cpp` | measured on hardware, then set in the test commands. It must include the driver's `tx_at_lead_us`, which Spinel does not report: 0 for the nRF52840, 1.69 ms for the ESP32-C6 and H2 ([ieee802154-enhanced.md](ieee802154-enhanced.md#7-a-driver-declares-how-early-it-wants-a-timed-tx) decision 7) |
| Spinel buffers | TX 2048 B, HDLC chunk 2048 B, HDLC RX 512 B | `ncp_config.h` | memory budget |

**Time.** The host aligns its clock to the RCP's by `SPINEL_PROP_RCP_TIMESTAMP` round trips,
taking the midpoint (`radio_spinel.cpp` `CalcRcpTimeOffset`), when it is a Thread 1.2 CSL
transmitter. The RCP answers with `otPlatTimeGet`, which the `rcp` role defines as the radio's
`now_us`, the clock of every frame timestamp ([Clocks](#clocks)). Received frames carry that
64-bit timestamp; timed transmits carry a 32-bit base and delay in the same clock
(`ncp_base_radio.cpp`). The offset error is at most half the round trip's asymmetry, and launch
accuracy is the radio's ([ieee802154-enhanced.md](ieee802154-enhanced.md#5-timing-budget)), not
the alarms'.

**Memory.** The nRF52840 has 1 MB of flash and 256 kB of RAM ([nRF52840 Product Specification
v1.11](https://docs.nordicsemi.com/r/bundle/ps_nrf52840), Key features). The RCP adds the Spinel
buffers above, the adapter's frame copies, and the USB stack's, and drops the node's settings
cache, MLE, mesh and Mbed TLS. The implementation records the example's flash and RAM in its PR;
there is no figure here because none has been measured.

### 6. Spec rules

| Source | Rule | Host test |
| --- | --- | --- |
| `ncp_hdlc.cpp` `EncodeAndSend` | the send callback takes the whole chunk | a chunk sent while closed, while settling, and across DTR low |
| `hdlc.hpp` | flag `0x7E`, escape `0x7D`, CRC-16 FCS; a bad frame is dropped | round trip of every byte value; split at every offset; corrupted CRC; a truncated frame before a whole one |
| `spinel_driver.cpp` `Init` | the host sends `RESET` right after opening, with no wait | `RESET` inside the settle time is answered once it ends |
| `spinel_driver.cpp` `WaitResponse`, `radio.cpp` `no-reset` | a host that skips `RESET` waits for an unsolicited reset status | reopen with no `RESET`: the held status arrives when the settle time ends, and the radio is disabled |
| `ncp_base.cpp` `CommandHandler_RESET` | stack reset clears keys and the counter; platform reset reaches `otPlatReset` | keys, reset, same keys: counter above the record; `RESET` platform with a chunk in flight |
| `radio_spinel.cpp` `RestoreProperties` | restore order keys then counter | same, through restoration |
| `key_manager.cpp`, `mle.cpp` `Restore` | counters to 0, keys, then the stored counter | counter floor holds through that order |
| `radio.hpp` `kRequiredRadioCaps` | required capabilities | the RCP's `RADIO_CAPS` answer |
| `ncp_base_radio.cpp` `SPINEL_PROP_RCP_ENH_ACK_PROBING` | the subject configures probing in the radio | set probing over Spinel; the radio's next enhanced ACK to that peer carries the metrics; clear it |
| `link_raw_api.cpp` `otLinkRawGetRadioTime` | the timestamp is `otPlatTimeGet` | `SPINEL_PROP_RCP_TIMESTAMP` read between two received frames lies between their timestamps |
| `ncp_base.cpp` `NcpBase::Log`, `spinel_buffer.cpp` `InFrameBegin`, `ncp_hdlc.cpp` `EncodeAndSend` | logs neither corrupt nor starve responses. One already-submitted HDLC chunk can precede a response. | log flood while a chunk is in flight and a command response becomes ready |

### 7. Consumer trace

| Consumer | Uses | Needs from this design |
| --- | --- | --- |
| `ot-br-posix` `otbr-agent` | Spinel over HDLC over `/dev/ttyACM*` or a UART | capabilities, versions, reset reply, counters, timestamps, probing, logs |
| `ot-daemon` | same | same |
| OpenThread POSIX `ot-cli` | Spinel over a pseudo-terminal | the host integration test |
| node roles | none | `radio.zig`, `alarm.zig`, `crypto.zig` shared, behaviour unchanged |

## Test plan

| Level | Command | What it proves |
| --- | --- | --- |
| Host unit | `zig build test` in `modules/openthread` | tables 3, 4 and 6 over a scripted transport and the simulated radio (`test/sim.zig`); counter floor through reset, restoration and host restart orders; the cases below |
| Hardware fixtures | `zig build test` in `examples/nordic/nrf5x` and `port/nordic/nrf5x` | UARTE flow through STOPRX and FLUSHRX, and the Nordic driver's graceful sleep and timed RX ownership |
| Host integration | `zig build test-rcp-host` in `modules/openthread`, Linux only | Spinel and HDLC against OpenThread's own host code |
| Build | `zig build check` in `modules/openthread`; `zig build -Dexample=openthread_rcp -Doptimize=ReleaseSmall` in `examples/nordic/nrf5x`; `scripts/image_compare.sh` from the CDC DTR prerequisite to the RCP tip | links without Mbed TLS or node symbols; opt-in |
| Hardware | below | #51's acceptance |

The image comparison starts after the shared CDC DTR change. That prerequisite changes images
using CDC even when they do not include the RCP.

Host unit cases, each over the scripted transport (DTR, terminal generation and session under test
control) and the simulated radio:

1. `RESET` arrives 1 ms after DTR rises: OpenThread gets it, the reply leaves only after 10 ms.
2. Suspend and resume with the port open: no DTR request, no session change; the phase stays
   `open` and the next command is answered.
3. DTR low during a transmit, during a retry, with a `receive_at` window pending, and during a
   poll's response window: after the pass that sees it, the radio is disabled, no frame or ACK
   reaches the medium, and the counters spent before it are in the records.
4. A DTR low and high both latched between two passes: one pseudo reset, then `settling`.
   Queue old-session PHY enable and raw-stream enable commands before observing the edge.
   Repeat for bus reset and reconfiguration. The old commands never enable the radio.
5. Reopen with no `RESET` (a `no-reset` host): the held reset status is the first output, and the
   radio stays disabled until `PHY_ENABLED`.
6. `RESET` platform with a chunk in flight: `otPlatReset` returns without re-initialising,
   the pseudo reset runs before the pass's radio events and tasklets (a frame the simulated
   radio received in the same pass and a command queued after `RESET` both stay out of the old
   instance). `abort` discards its unsent tail and there is no stale `otNcpHdlcSendDone`. A
   packet already submitted to USB may complete. The first frame generated by the new instance
   is reset status and no other pre-abort bytes are sent after that packet. Decode the entire
   stream with OpenThread's decoder, including the submitted prefix ending in an escape byte.
7. `SPINEL_PROP_RCP_TIMESTAMP` on the simulated radio, whose clock is offset from the
   `ClockDevice`: the value lies between the timestamps of the frames received before and after.
8. Enhanced-ACK probing over Spinel: register a peer, receive its frame, check the ACK's link
   metrics IE; clear it.
9. Source match past 16 entries: the add fails with `OT_ERROR_NO_BUFS`, and with matching off
   every data request gets frame pending.
10. Stack RESET during transmit, retry, energy scan and a pending `receive_at` window. The
    radio stops without reaching either busy assertion in `radio.cpp` `Radio::Init`, counters
    spent before disable survive, and `RESET_POWER_ON` leaves over the original transport.
11. Raw-stream sleep and PHY disable during a staged TX, active TX, retry and scan. Subsequent
    `STREAM_RAW` cannot overwrite an owned buffer, and a fresh transmit works after sleep or
    re-enable. Hold sleep across the no-ACK retry timer, including when sleep preceded the
    retry's internal Receive call. Confirm the outstanding request receives its terminal status.
12. A beacon request sent from sleep receives the peer's beacon response. A scan started from
    sleep also returns to receive with idle RX enabled.
13. Stack RESET and a DTR drop with a backed-up queue and an unfinished frame ending in an
    escape byte. OpenThread's decoder sees the old fragment, then the reset status and
    the reply to a following query. The same decoder recovers after a fresh UART boot.
14. More than 32 rolling key changes across a reset and key-index wrap. In a dataset A → B → A
    switch, dataset B uses its host-supplied counter and A resumes above its persisted floor.
15. Flood logs while one response is in flight and another is queued. Both responses precede
    the logs and every decoded frame has a valid FCS.
16. Raw-stream sleep retires a one-shot with RX-on-when-idle disabled, finishes a frame and its
    ACK, and preserves an active timed RX window. Sleep, disable and both Spinel resets deliver
    their responses with an undrained fault, and resets retain the counters.
17. The example's UART register fixture sends a short command after a full DMA buffer with
    either an empty or a nonempty FIFO. An empty flush never republishes the last RX amount.
    Drive a burst across three DMA buffers with polling stalled across each handoff,
    then compare the complete byte stream.
18. Retune during frame reception or its automatic ACK and check the channel after the
    exchange. Exercise receive-window scheduling, TX, scan, and disable during an owned
    exchange and explicit operations over an active timed window.
19. Close an idle poll window with raw Sleep and preserve a poll response already being
    received. Check that a fault-aborted TX and a repeated idle-RX property write preserve the
    requested idle policy. Reject invalid channel writes and stream admission, and retain the
    previous channel if the HAL refuses a retune.
20. Fault the radio during final ACK wait and after consuming a one-shot. Neither case
    creates a new receive. Faulting before a one-shot is consumed restores its channel.
    Repeat `PHY_CHAN` and raw stream enable after ADDRESS latches and verify that only the
    originally armed frame is received and ACKed.
21. Cross same-channel Receive, another-channel Receive, and Sleep with an owned frame
    finishing after Sleep, a poll window, a fault during that window, an idle-RX policy
    change, and a deferred retune. Reject the owned frame by CRC and address filtering
    and verify that the last successful call determines whether and where RX continues.
22. Retire a poll window after accepting a Receive with untimed TX, timed TX,
    energy scan, and CCA, with idle RX enabled and disabled. Check the requested
    channel after each terminal. Fault an RCP while the deferred Receive is
    pending and verify it restores the request. Reject an out-of-band STREAM_RAW
    channel with the default and an explicit post-TX receive channel. Verify the previous
    listening channel and PHY_RSSI still work.
23. With a bootloader hook, hold an earlier reply in flight, request bootloader
    entry with and without a transaction ID, and verify that the hook runs only
    after the queued output completes. Without a hook, verify `UNIMPLEMENTED`
    for both tagged and untagged resets and continued command processing.
24. `test/receive_contract.zig` supplies a reference model for receive ownership,
    listening channel, and command or terminal status. The simulator-backed Spinel
    RCP and the Nordic register fixture each run the same 4,096 seeded traces of
    eight actions, checking every prefix. Nordic staging requires a real Busy
    response from the completion queue before the fixture retains the TX request.
    The traces exercise Sleep and Disable while staged, alternate post-TX channels
    after success, a timed miss and an ACK-wait fault, and retry backoff after no
    ACK or an ACK-wait fault. A later fault or timed miss checks that the new
    channel persists. Separate native Nordic tests cover poll renewals with and
    without coexistence. Other traces include timed receive, RX policy changes,
    poll promotion, scans, and CRC or address rejection. One step delivers both a
    streaming channel write and an idle-RX enable before draining a pending fault.
    Generated Nordic Spinel traces run the RCP on both HAL profiles through PHY cycles,
    scan batches, grant changes, and session changes. A coexistence hardware fault ends
    reception and the host receives an error. For both UART reset types, put an old
    command in the alternate DMA buffer and another in the FIFO. The reset reply arrives
    with no command from either buffer executed.
    The Sleep-during-poll step delivers a Frame Pending ACK and a peer response
    before the RCP resumes foreground processing. Dedicated Nordic tests cover
    the two sender-ACK completion paths.
25. Fill each source-match table and insert again with a fault pending or raised
    during the HAL call. Verify NO_BUFS and that recovery leaves matching enabled.

**Host integration.** Two processes, because OpenThread's radio-only build and its FTD build
define the same `ot::` symbols with different configurations and cannot share one:

- the RCP: the `rcp` role built for the host, over the simulated radio, with a pseudo-terminal as
  its UART-style transport (open from boot);
- the host: OpenThread's POSIX `ot-cli`, built by the same `build.zig` from the pinned OpenThread
  (`src/posix/platform` and `src/posix` sources from their CMake lists, the FTD core, the CLI and
  the Mbed TLS the node roles already fetch), not in daemon mode, so it needs no network
  interface and no root (`openthread-core-posix-config.h` turns `PLATFORM_NETIF` on only for the
  daemon). It reaches the RCP with `spinel+hdlc+uart://<pty>`.

The test drives `ot-cli`: bring-up (reset, version, capabilities), `dataset init new`,
`dataset commit active`, `ifconfig up`, `thread start` until the node is leader, then kills and
restarts `ot-cli` against the same RCP process, and checks on a second simulated radio in the RCP
process, a passive listener, that no frame counter repeats between sessions. Each session sends
link-local multicast after it becomes leader so the listener observes secured MAC traffic.
The simulated medium lives in one
process (`test/sim.zig`), so a second Thread node cannot join it here; attach, routing and ping
between nodes are the hardware run's.

On hardware, with `ot-br-posix` v2026.12.0 on Linux and the RCP on an nRF52840 board with native
USB and a UF2 bootloader, over CDC:

1. `otbr-agent` with radio URL `spinel+hdlc+uart:///dev/ttyACM0`; `ot-ctl dataset init new`,
   `dataset commit active`, `ifconfig up`, `thread start`: the border router leads.
2. ESP-IDF v6.1.1 `examples/openthread/ot_cli` on an ESP32-H2 or C6: `dataset set active <tlvs>`,
   `ifconfig up`, `thread start`; it attaches as a child, then a router.
3. Ping both ways, small and fragmented: `ot-ctl ping <mesh-local>` and `ping <address>` on the
   ESP; loss counted.
4. On a systemd installation, restart with `systemctl restart otbr-agent`, then exercise
   crash recovery with `systemctl kill --signal=SIGABRT otbr-agent`. The network returns
   and the ESP stays attached. The unit uses `Restart=on-failure` and excludes SIGKILL
   through `RestartPreventExitStatus`. CMake installs the unit when systemd installation
   is enabled and pkg-config supplies `systemdsystemunitdir`. Without the unit directory,
   CMake installs an LSB init script without automatic restart. [Unit template](https://github.com/openthread/ot-br-posix/blob/main/src/agent/otbr-agent.service.in), [CMake unit lookup](https://github.com/openthread/ot-br-posix/blob/main/CMakeLists.txt), [Agent installation](https://github.com/openthread/ot-br-posix/blob/main/src/agent/CMakeLists.txt), [LSB init script](https://github.com/openthread/ot-br-posix/blob/main/src/agent/otbr-agent.init.in).

   The 802.15.4 sniffer ([ieee802154-sniffer.md](ieee802154-sniffer.md)) checks
   that no source repeats a frame counter (`wpan.aux_sec.frame_counter`), and that the RCP sends
   no ACK while the port is closed (confirms the DTR behaviour on Linux).
5. `otbr-agent` with `no-reset` in the radio URL, started after a stop: it comes up.
6. Host suspend and resume with `otbr-agent` running: the session continues.
7. RCP reset while the host runs, under a unit with `Restart=on-failure`: the host exits and
   restarts, and the network returns. The host does not recover on its own: OpenThread's
   `OPENTHREAD_SPINEL_CONFIG_RCP_RESTORATION_MAX_COUNT` is 0 in `ot-br-posix`, and the LSB script
   of step 4 leaves the agent down.
8. CSL: an ESP sleepy child with CSL; transmissions land in its windows (sniffer timestamps).
9. Link metrics: an ESP built as a link-metrics initiator (`CONFIG_OPENTHREAD_LINK_METRICS`, off
   by default) registers enhanced-ACK probing with the border router (the CLI's `linkmetrics
   config` with `enhanced-ack register`); the border router's ACKs to it carry the metrics
   (sniffer).
10. `ot-daemon` with `ot-ctl` forms the same network.
11. A run of hours with pings each second and periodic host restarts; zero radio faults and no
    repeated counter.

## Prior art

Versions read: OpenThread v2026.12.0, `ot-br-posix` v2026.12.0, `ot-nrf528xx` main, ESP-IDF
v6.1.1, Linux v7.4-rc6 (`drivers/usb/class/cdc-acm.c`, `drivers/tty/tty_port.c`).

- **`ot-nrf528xx`** (BSD-3-Clause): the nRF52840 RCP. Reused: CDC with output gated on DTR and a
  settle delay, input passed at once, pseudo reset on CDC, clearing the pending transfer in it,
  software retransmit, AES on ECB (`crypto.c`). Differs: it also turns on software TX security,
  TX timing and RX timing (`openthread-core-nrf52840-config.h`), where we keep them in the radio;
  it holds output while closed and does nothing else on DTR low, where we also run a pseudo reset
  so the radio stops; its source-match tables are smaller (decision 2); its logs go to a
  platform-defined output, ours go to Spinel, so a stock host shows them.
- **ESP-IDF `examples/openthread/ot_rcp`** (Apache-2.0): UART at 460800 without flow control, or
  USB Serial/JTAG; software CSMA, retransmit, TX security and TX timing; PSA crypto. Its config
  routes logs to Spinel (`OPENTHREAD_CONFIG_LOG_OUTPUT_APP`), and its defaults set the log level
  to none (`sdkconfig.defaults`, `CONFIG_OPENTHREAD_LOG_LEVEL_NONE`), so a stock image sends no
  logs. It enables the link-metrics subject only with `CONFIG_OPENTHREAD_LINK_METRICS`, default
  off (`Kconfig`). Reused: the baud rate and the log route. Differs: we keep security and timing
  in the radio, log warnings by default, and enable the subject.
- **OpenThread `examples/apps/ncp`**: the reference main loop and pseudo-reset path.
- **In this tree**: the node ([openthread.md](openthread.md)) for the adapter and owner routing;
  the [sniffer](ieee802154-sniffer.md) for an 802.15.4 stream over CDC that keeps reading commands
  while the host is not reading; [USB device stack](usb-device.md) for the CDC driver and the
  configuration generation.

## Shared patterns

- [Thread over OpenThread](openthread.md): radio adapter, alarms, crypto hooks, opt-in.
- [IEEE 802.15.4 enhanced MAC](ieee802154-enhanced.md): key and counter contracts.
- [USB device stack](usb-device.md): CDC.

## Gaps and their fixes

| Gap | Where | Fix |
| --- | --- | --- |
| No terminal session identity | `CDC.zig` | `session()` generation, advanced at every DTR edge |
| Counter hold calls `Mle::Store`; the counter-report raise calls `KeyManager` | `radio.zig`, `owner.zig`, `shim.cpp` | the `rcp` role's counter floor (decision 3); `shim.cpp` not compiled |
| Settings check calls `Settings::NetworkInfo` | `platform.zig`, `shim.cpp` | settings not compiled in the `rcp` role |
| `otPlatLogOutput` defined twice | `platform.zig`, `ncp_base.cpp` | compiled out in the `rcp` role |
| `aes` optional with Mbed TLS behind it | `crypto.zig`, `abi.c` | required in the `rcp` role; the Mbed TLS branch removed at compile time |
| Node config sets the CSL transmitter to `OPENTHREAD_FTD` | `openthread-core-microzig-config.h` | the `rcp` role's own header (decision 1) |
| No `otPlatTimeGet`; the weak default returns `UINT64_MAX` | `radio_platform.cpp` | `Rcp` defines it on the radio's `now_us` |
| `SubMac::Disable` stops on a busy sleep and LinkRaw ignores the error | `radio.zig`, `sub_mac.cpp`, `link_raw.cpp` | defer RCP sleep through operation completion and retry backoff. Disable seals publication and cancels work from every phase |
| Stopping ordinary RX can interrupt an exchange or clear a timed window | `radio.h` `otPlatRadioSleep` and `otPlatRadioReceiveAt`, Nordic `ieee802154.zig` | the RCP's `sleep_after_receive` hook retires listening at the exchange boundary and leaves timed RX armed |
| `Radio::Init` asserts that sleep and disable succeed when the radio is enabled | `radio.cpp` `Radio::Init` | defer RESET, then quiesce the radio and rebuild the instance and HDLC encoder before calling upstream |
| ESP32-C6/H2 radio lacks timed transmit and receive, and receive-after-transmit | `port/espressif/esp/src/hal/radio/ieee802154/portable_core.zig` | step 4 of [openthread.md](openthread.md#implementation-steps); the RCP follows it |

`IEEE802154_Radio` needs no new call. The RCP initializer binds the Nordic enhanced driver's
`sleep_after_receive` hook for graceful sleep. The driver's existing `disable` stops any
operation, and the counter floor uses the events it already sends.

## Status

The `rcp` role, the USB CDC transport and the nRF52840 image are implemented and run on hardware
over USB CDC. The UART build (UARTE, 460800 baud, no RTS/CTS) is built only. There is no ESP32-C6 or
ESP32-H2 image: their radio does not yet pass the capability check in `radio.zig`.

## Open questions

- **Host liveness on UART.** UART has no DTR. The only periodic host traffic is time sync, every
  60 s and only on a Thread 1.2 CSL transmitter (`src/posix/platform/radio.cpp`), and Spinel does
  not promise it. There is no silence timeout: the counter floor is the only protection, so a host
  stop followed by a chip power cut can repeat counters spent in between.
- **Host restoration.** Tested with `ot-br-posix`'s default only (no restoration, service restart). A
  host built with `OT_RCP_RESTORATION_MAX_COUNT` is untested.
- **First chip after nRF52840.** Not decided. ESP32-H2 over USB Serial/JTAG needs no UART bridge.
