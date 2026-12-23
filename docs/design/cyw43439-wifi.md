# CYW43439 Wi-Fi lifecycle

Covers: drivers/src/wireless/cyw43439.zig, drivers/src/wireless/cyw43439/wifi.zig, drivers/src/wireless/cyw43439/ioctl.zig, drivers/src/wireless/cyw43439/bus.zig, port/raspberrypi/rp2xxx/src/hal/drivers.zig, port/raspberrypi/rp2xxx/src/hal/cyw43439_pio_spi.zig

## Purpose

`drivers/src/wireless/cyw43439/wifi.zig` drives the CYW43439 firmware over ioctls: a station join,
an access point (AP), and the join events the firmware sends back. The chip's mode lives in the
firmware; the driver keeps a copy (`role`, `ap_undo`, `join_state`) that decides which events
count, what the link reports and which calls may run. This doc covers keeping that copy true when
an ioctl fails part way through starting or stopping an AP or joining a network, when the chip
answers or sends events in an order the sequence did not expect, and when the caller restarts the
chip to recover. Frame handoff and lwIP are in [Network and lwIP](network.md).

## Code map

- `wifi.zig:start_ap`, `wifi.zig:stop_ap`: the AP ioctl sequences, rollback and
  resumable teardown.
- `wifi.zig:join`, `wifi.zig:JoinPoller`: the station join.
- `wifi.zig:begin`, `wifi.zig:reset_join_state`: enter and leave a role.
- `wifi.zig:handle_event`: join events to `event_log` and `join_state`.
- `wifi.zig:response_poll`: one ioctl's wait. It accepts only replies whose `id` is the current
  `request_id` and whose command matches. It checks status with `ioctl.zig:CDC_Header.status_ok`
  and returns `Cyw43NoResponse` when the `response_wait` idle budget expires or the
  optional packet limit is reached. Station restart leave uses a 32-packet limit.
- `ioctl.zig:Cmd`: defines `disassoc` (`WLC_DISASSOC`, ioctl 52, no data), sent by
  `join`, `start_ap` and the best-effort leave before a station restart.
- `wifi.zig:init` and `wifi.zig:restart`: construct or recover the driver, load firmware, then run
  the Wi-Fi configuration block (`country` .. `set_band`) in `configure` (see "Command status").
- `wifi.zig:recv_zc`, `wifi.zig:poll`, `cyw43439.zig:recv_zc`, `cyw43439.zig:send_zc`: data
  frames, link state and the TX gate.
- `cyw43439.zig:init`: assigns the bus and a reset `wifi.zig` state, then runs `Bus.init` and
  `wifi.zig:init`.
- `port/raspberrypi/rp2xxx/src/hal/cyw43439_pio_spi.zig:init`: claims the PIO state machine, loads
  the gSPI program and calls `power_cycle`, which drives the bus lines and WL_ON
  (`Pins.pwr`) through the chip's power-up.
- `port/raspberrypi/rp2xxx/src/hal/drivers.zig:WiFi`: the port wrapper. `init` runs
  `cyw43439_pio_spi.zig:init`, then `Cyw43439.init`. For recovery, `restart` calls
  `Cyw43439.restart` with the port power-cycle callback.

## Invariants

- **A command succeeds only on status 0.** `status_ok` accepts only 0. For a reply with the current
  `id` and matching `cmd`, a nonzero status gives `Cyw43InvalidCommandStatus` (*rejected*:
  the chip answered). A mismatched `cmd` gives `Cyw43UnexpectedCommand`, an exhausted reply
  budget gives `Cyw43NoResponse`, and a bus or parse error passes up from `read`. Those outcomes
  leave it unknown whether the chip applied the request. The only status exceptions are named
  call sites (see "Command status").
- **The undo set records the mode changes that may have taken effect.** `ap_undo` holds the flags
  `ap` (for `set_ap 1`) and `bss` (for `bss 1`). Each is set before its request is written and is
  cleared during teardown only when its inverse answers 0. A start step that fails, rejected or
  unknown, keeps its flag, so its inverse is sent even when the step did not take effect.
- **`role` names the phase** (`none`, `station`, `access_point`, `ap_teardown`):
  - `ap_undo` is empty in `none` and `station`;
  - `access_point` holds from `start_ap`'s `begin` until a step fails, and after `start_ap`
    returned success; between calls it means `start_ap` succeeded, and `ap_undo` holds both flags;
  - `ap_teardown` holds whenever a teardown has begun (inside `stop_ap` or the rollback) and has
    not finished. A teardown that finds `ap_undo` empty finishes at once. Recovery can end
    the phase by power-cycling the chip.
- **Teardown reaches `none` once both inverse flags clear.** A failed inverse leaves its flag
  set, and the next `stop_ap` resumes there. Every `configure_ap` failure enters teardown.
  A failed `set_auth 0` leaves both flags clear, so teardown sends no inverse and reaches
  `none` immediately. A successful power cycle also ends the old AP and clears the flags.
- **Both `join` and `start_ap` run the station leave sequence before configuring.** From
  `station`, they require a successful strict `WLC_DISASSOC` reply and allow time for a
  disconnect event, whatever `join_state` says (see "Leaving a station association").
  From `none`, neither sends it.
- **Station failures report the last event-derived state.** A leave failure preserves the
  station role, event log, join state and sticky error, subject to normal event processing.
  A join configuration failure or rejected `set_ssid` leaves `idle`. An unknown `set_ssid`
  leaves `station` with the event outcome recorded in its wait.
- **Counting starts at the request that starts the role.** Before writing `set_ssid` or `bss 1`,
  the driver clears `err`, sets `join_state` to `.joining` and replaces `event_log` with the
  marks for the new operation. An open join marks `psk_sup` done. AP start marks `auth`,
  `psk_sup` and `set_ssid` done. The reset erases events recorded by the earlier waits.
  An accepted or unknown `set_ssid` preserves the outcome recorded in its wait. An accepted
  `bss 1` preserves the AP outcome. A rejected, unanswered, or unreadable `bss 1` enters
  rollback and clears the AP link state.
- **Recorded outcomes survive later events.** The first failure while a station is joining
  stays in `err` even if the link recovers. Join and receive readers check the recorded error
  before using live link state. Scan results stay queued through completion.
- **One scan slot holds the current operation.** `scan` replaces that slot before writing
  `escan`. Results require a matching firmware `sync_id` in the running slot. Events with
  readable mismatched IDs are ignored. A terminal event without a readable header cannot
  be correlated and completes whichever scan is running. Admitted `join` and `start_ap` calls,
  `stop_ap` in an AP role, and restart abort a running scan. First initialization creates an
  empty scan slot.
- `join` and `start_ap` send no ioctl in `access_point` or `ap_teardown`. The raw ioctl calls
  (`set_var`, `set_cmd`, `get_var`) are not tracked: a caller that changes the mode through them
  owns the result.
- A reply to an earlier request (an id other than the current `request_id`) never completes a
  wait. `response_poll` skips it; `poll` and `recv_zc` log it as "unexpected command response". So
  a late OK to a timed-out inverse is discarded and its flag stays set.
- **Log recoverable failures at `warn`.** This includes errors returned to the caller and
  unexpected packets the driver discards. Reserve `err` for failures that stop execution,
  such as an lwIP assertion.
- **Every event packet reaches `handle_event`.** `poll`, `recv_zc` and every ioctl wait use
  the same dispatch. Data frames read during a wait or by `recv_zc` in `ap_teardown` are dropped
  quietly. A successful `recv_zc` returns length zero only when there is no packet pending.
- All of this runs in the one foreground context that also polls the chip
  ([Network and lwIP](network.md), Bare metal). No ISR writes driver state, and `handle_event`
  changes only `event_log`, `join_state`, `err`, the station leave latch and the scan state, so an event handled during a
  wait cannot start another entry point: none runs while `start_ap`, `join` or a teardown runs.
- **First initialization writes fresh state.** `Cyw43439.init` assigns the bus, Wi-Fi state
  and MAC before its first fallible step. Direct `wifi.zig:init` reads only the supplied bus
  pointer before assigning the state.
- **Restart preserves AP bookkeeping until the power cycle succeeds.** It aborts a running
  scan before invoking the callback. If power cycling fails, the driver keeps its role, AP
  undo flags and MAC. A station leave can update the bus window and station bookkeeping before
  the callback. Once it succeeds, restart clears the AP state and scan ID before bus and
  firmware initialization, while preserving an `.aborted` result.

## Lifecycle

### What the chip answers

A bench probe on a Pico 2 W (CYW43439 firmware 7.95.88, the image in this tree) recorded the raw
CDC status of each ioctl before `status_ok` judged it. The probe used the firmware sequences
that preceded the AP lifecycle changes, plus explicit `WLC_DISASSOC` and power-up runs. Each
command was encoded as `wifi.zig`
encodes it (`apsta` one byte and `bss` two u32 words, bsscfg index 0 then value). The probe read
the mode back with `get_var("apsta")`, `WLC_GET_AP` (ioctl 117) and `get_var("bss")` (index 0). The
station runs joined an ESP SoftAP (WPA2, protected management frames capable); its leave reasons
are ESP-IDF's `wifi_err_reason_t` (`esp_wifi_types_generic.h`): 2 `WIFI_REASON_AUTH_EXPIRE`, 8
`WIFI_REASON_ASSOC_LEAVE`, 209 `WIFI_REASON_SA_QUERY_TIMEOUT`.

| Command (chip state) | Answer | Read back after |
| --- | --- | --- |
| `apsta 0` or `apsta 1` not bracketed by `down` and `up` (including `init`'s write before `up`) | 0xFFFFFFFB | `apsta` unchanged (0 after `init`) |
| `apsta 0` or `apsta 1` bracketed by `down` and `up` | 0 | `apsta` follows the write |
| `init`'s `ampdu_rx_factor 0` | 0xFFFFFFFB | not read |
| every other command of `init` (`clmload` .. `set_band`), and `read_mac`'s `cur_etheraddr` | 0 | `apsta` 0, `WLC_GET_AP` 0, `bss` 0 |
| `escan` | 0; the scan completes with results | unchanged |
| open, WPA2 and WPA3 `start_ap` (`set_auth 0` .. `bss 1`; `sae_password`, `mfp 2` and SAE `bsscfg:wpa_auth` included) | 0 each | `WLC_GET_AP` 1, `bss` 1 |
| their `stop_ap` (`bss 0`, `set_ap 0`) | 0, 0 | `WLC_GET_AP` 0, `bss` 0 |
| `start_ap`, `stop_ap`, `start_ap` with nothing between | 0 each | `WLC_GET_AP` 1, `bss` 1 |
| raw `set_ap 1`, then `bss 0` (AP mode on and BSS down, as a rollback after a failed `bss 1` meets it) | 0, 0 | `WLC_GET_AP` 1, `bss` 0 |
| then `set_ap 0` (the owner's case) | 0 | `WLC_GET_AP` 0, `bss` 0 |
| raw `set_ap 1`, raw `set_ap 0`, then `start_ap` (the owner's case on the chip) | 0 each | `WLC_GET_AP` 1, `bss` 1 |
| `set_ap 0` and `bss 0` with nothing to undo (before any AP, after a stop, repeated) | 0 | unchanged |
| `WLC_GET_AP` while `apsta` is 1 | reads 1, after `set_ap 0` too | |
| WPA2 `join` (`mcast_list` .. `set_ssid`) | 0 each; `.joined` | `bss` 1 |
| `start_ap` from that associated station, then `stop_ap` | 0 each; the driver receives link-down and disassoc events; the SoftAP logs no leave and keeps the station | `WLC_GET_AP` 1, `bss` 1; after the stop 0, 0 |
| WPA2 `join` soon after that `stop_ap` | 0 each; events `auth`, `assoc`, `link` up, `join`, `set_ssid` succeed, then `psk_sup` with status abort and reason 15: the `JoinPoller` returns `Cyw43WpaHandshake`. The SoftAP logs leave reason 2, then 209 | `bss` 1 |
| WPA2 `join` again, after the SoftAP dropped the station | 0 each; `.joined` | |
| `WLC_DISASSOC` from an associated station | 0; the SoftAP logs leave reason 8 | |
| then `start_ap`, `stop_ap`, WPA2 `join` | 0 each; `.joined` | `bss` 1 |
| `Cyw43439.init` over a running AP | `Bus.init` fails at its first test-register read with `Cyw43RoTestReadFailed`, promptly; no ioctl sent; a following `start_ap` is rejected, and `stop_ap` answers 0 | AP still up (`WLC_GET_AP` 1, `bss` 1); after the `stop_ap` 0, 0 |
| `wifi.zig:init` alone over a running AP | `Cyw43NoResponse` at the CLM load, its first ioctl; a following `start_ap` is rejected | `WLC_GET_AP` 0, `bss` 0 |
| WL_ON cycle alone over a running AP, then `Cyw43439.init` | `Cyw43RoTestReadFailed`: the test register reads another value | every read fails |
| the power-up `cyw43439_pio_spi.zig:init` does, then `Cyw43439.init` (after each case above: after the `Cyw43439.init` and `wifi.zig:init` cases it ran once their AP was stopped, so never over a running AP) | succeeds; then `start_ap` and `stop_ap` 0 each | 0, 0 after the init and after the stop |
| `join` with open security | not probed | hardware matrix (Verification) |
| `WLC_DISASSOC` after leaving and draining both events | status 0, no second disconnect event (probe of a repeated leave) | hardware matrix (Verification) |

The reason value in a CYW43439 `psk_sup` event is the firmware's; this tree defines no table for
it, so the doc records only the number.

Transient `auth` statuses can precede successful joins. Treating them as terminal
failures latches `Cyw43Authentication` even when the firmware completes the association.

The driver uses these measurements as follows.

- **`apsta` writes from the driver are not applied**, and for `apsta` 0xFFFFFFFB means "not
  applied". `init`'s `apsta 1` is not applied either, so the chip runs with `apsta` 0 throughout;
  AP setup and teardown omit the unbracketed `apsta` writes.
- **The inverses answered 0 in every state probed**, every state a rollback or a retry can meet
  included: `bss 0` with AP mode on and the BSS down, `set_ap 0` there, and both with nothing to
  undo. So a teardown retry finishes whenever the chip answers, and a redundant inverse needs no
  special case.
- **`bss` and `WLC_GET_AP` reads follow their writes**, except `WLC_GET_AP` while `apsta` is 1.
  The driver tracks outstanding AP steps in `ap_undo` without probing those variables.
- **Only `apsta` and `init`'s `ampdu_rx_factor` need the 0xFFFFFFFB exception.** The later
  station probe found the same status on `mfp` while associated (see "Leaving a station
  association"). The driver keeps `mfp` strict and sends it after leaving.
- **`join` and `start_ap` from `station` must send `WLC_DISASSOC` first** ("Leaving a station association"), and
  **only the port's power-up re-initialises a running chip** ("Recovery").

### Phases

| Phase (`role`) | Chip doing | Entered by | Left by | Owner |
| --- | --- | --- | --- | --- |
| `idle` (`none`) | no driver-tracked AP, BSS or station association; earlier configuration can remain | init; restart after a successful power cycle; completed teardown; failed `join` during configuration or with a rejected `set_ssid` | admitted `join` or `start_ap` | foreground |
| `station` | joining, associated, disjoined or uncertain (for example, an unanswered `set_ssid`) | admitted `join` after any required leave | successful leave ioctl for `start_ap` → `access_point`; successful restart power cycle, join configuration failure or rejected `set_ssid` → `idle`; failed leave → stays | foreground; events move `join_state` |
| `access_point` | switching to AP and recording attempted mode steps in `ap_undo`; after setup, the link follows events | admitted `start_ap` via `begin` after any required leave | any `configure_ap` failure or `stop_ap` → `ap_teardown`; successful restart power cycle → `idle` | foreground; the `bss 1` boundary resets link tracking and `link` events update it |
| `ap_teardown` | host link is down; the undo flags determine whether the chip needs an inverse | `stop_ap` in an AP role or any `configure_ap` failure | completed teardown or successful restart power cycle → `idle`; failed inverse → stays | foreground |

Teardown clears the host link state and sends the inverse of each set flag in order,
`bss 0` then `set_ap 0`. With both flags clear it goes directly to `idle` without sending an
inverse or waiting. See "Inverse outcomes".

`start_ap` runs teardown once on any `configure_ap` error, with the same steps and wait as
`stop_ap`; an `errdefer` cannot change the error returned. If the rollback finishes, `start_ap`
returns the failing step's error. If not, it logs the failing step's error and returns
`error.Cyw43ApTeardownPending`, as the ESP handle's `init` returns `WifiRollbackPending` (see Prior
art). The caller leaves `ap_teardown` with `stop_ap` or `WiFi.restart`.

### Start step outcomes

`start_ap` completes the station leave sequence before configuring AP mode and security. It
clears the log and writes its marks immediately before the `bss 1` request. Any `configure_ap`
failure enters teardown, and the flags select the inverses. Each configuration command uses
the AP wait and has a settle after success (Timing budget).

| Step | Flag (set before the request) | Status 0 | Rejected or unknown |
| --- | --- | --- | --- |
| `WLC_DISASSOC` and disconnect event (called in `station` only) | none | next after the event or the wait budget | no teardown; stays `station` ("Leaving a station association") |
| `set_auth 0` | none | next | enter `ap_teardown`. Both flags are clear, so clear host state and reach `idle` without an inverse or additional wait. |
| `set_ap 1` | `ap` | next | rollback: `set_ap 0` |
| `bsscfg:ssid` .. `2g_mrate` | none | next | rollback: `set_ap 0` |
| `bss 1` | `bss` | success: stays `access_point` | rollback: `bss 0`, `set_ap 0` |

For a failure after `set_ap 1` and before attempting `bss 1`, teardown sends only `set_ap 0`.
In the bench probe that inverse answered 0 and ended AP mode, and a following `start_ap` ran.

### Inverse outcomes

| Inverse | Status 0 | Rejected or unknown |
| --- | --- | --- |
| `bss 0` | done: clear `bss`; next | `bss` stays set; teardown stops; returns the error |
| `set_ap 0` | done: clear `ap`; teardown finished | `ap` stays set; teardown stops; returns the error |

Both answered 0 in every state probed, already undone included, so a redundant inverse (for a
start step that failed without taking effect, or after a late OK was discarded) completes like any
other. An inverse that is rejected or unknown stays pending: its flag stays set, and the teardown
stays in `ap_teardown` until a retry is answered with 0 or the caller restarts the chip (Recovery).

### Leaving a station association

On a Pico 2 W running firmware 7.95.88 against a PMF-capable WPA2 ESP32-C3 SoftAP, the
probe found that a second `join` rewrote security and
supplicant settings on the live association before `mfp` returned `0xFFFFFFFB`. The driver
stayed `.joining`. A subsequent `WLC_DISASSOC` answered 0, but the SoftAP logged the station
leaving only on the next join (reasons 2 and 209), which failed with
`Cyw43WpaHandshake`. With `WLC_DISASSOC` sent first and its events observed, the SoftAP
logged leave reason 8, all 11 join commands answered 0, and the station joined. From a fresh
association, the previous `start_ap` sequence (status 0 plus a 10 ms settle) worked. In a
repeated-leave run a raw `WLC_DISASSOC` returned 0 and the probe drained its disassoc and
link-down events. A subsequent `start_ap` sent `WLC_DISASSOC` again, received status 0 and
no second disconnect event, and started the AP.

A PMF-capable AP can retain the old station association through a power cycle.
Restart attempts the station leave before cycling power so the AP can release that
association. It uses the station role because the firmware may already be associated
while the link-up event is still queued.

Both entry points abort the scan and dispatch already queued events before writing strict
`WLC_DISASSOC` whenever the role is `station`, including `.joining` or `.disjoined`.
An unanswered `set_ssid` can leave the chip associated, and the chip can reassociate after a
disjoin (`wifi.zig:JoinPoller`). The role remains `station` during the leave. Once the request
is written, a successful `disassoc`, `disassoc_ind`, or `link` event with bit 0 clear
satisfies the wait. An event handled before the reply also counts. A subsequent link-up
updates station state and leaves that observation recorded. If the drain budget is exhausted
the helper waits the full settle budget without using queued disconnects to shorten it.
From `idle` the entry points go directly to configuration.

After a matching reply with status 0, configuration proceeds when a disconnect event is seen or
the best-effort wait expires. Packet read errors in the event drain and best-effort wait are
logged. A rejected or unknown ioctl reply returns an error before configuration or rollback
and preserves the station's event-derived join state, log and sticky error. If retrying the
leave fails or the chip no longer answers, `WiFi.restart` power-cycles the chip and resets
the driver to idle (Recovery). After a successful leave ioctl and settle, both calls use the
same configuration failure paths as from idle.

| Call made in `station` | Fails at | Ends in |
| --- | --- | --- |
| `join` or `start_ap` | argument check | unchanged |
| `join` or `start_ap` | rejected or unknown `WLC_DISASSOC` reply | `station`; preserves event-derived state, sends no configuration |
| `join` | configuration or rejected `set_ssid` | `idle` with log and error cleared |
| `join` | unknown `set_ssid` | `station` with the state, log and error recorded in the `set_ssid` wait |
| `start_ap` | `set_auth 0` | `idle` through `ap_teardown`, without an inverse or additional wait |
| `start_ap` | `set_ap 1` or later, rollback finishes | `idle` |
| `start_ap` | `set_ap 1` or later, rollback pending | `ap_teardown`; the finishing `stop_ap` gives `idle` |

### Recovery

Two cases need it: a teardown the chip keeps refusing or does not answer, and a chip that does not
answer at all, at boot included. The driver does not bound `stop_ap` retries; each failed retry
blocks the foreground for one AP wait (Timing budget), and the network stack is not polled
meanwhile, so a caller polls its interface between retries. When retries do not finish, the chip
stops answering, or an init fails, the caller runs `WiFi.restart`.

**Port power-up re-initialises the chip.** The bench probe over a running AP recorded:

- `Cyw43439.init` failed promptly with `Cyw43RoTestReadFailed`, and the chip stayed controllable:
  it rejected `start_ap`, and `stop_ap` answered 0 and ended its AP. `Bus.init` first reads the test
  register with 16-bit swapped accesses, as a chip expects after power-up, and the running chip
  had been switched to 32-bit words by the first `Bus.init` (`bus.zig:init`, setup registers;
  inference for why the read fails). The chip kept its AP.
- `wifi.zig:init` called directly failed with `Cyw43NoResponse` at the CLM load, and the chip then
  rejected `start_ap`.
- A WL_ON cycle alone left a chip whose test register read another value.
- The power-up `cyw43439_pio_spi.zig:init` does (state machine stopped, CLK and DATA driven low,
  CS high, then WL_ON low and high with its waits), then `Cyw43439.init`, succeeded after each of
  those, and `start_ap` and `stop_ap` then worked. Which difference from the WL_ON-only cycle
  matters (state machine stopped, CLK and DATA low, CS high) is not established. After the first
  two cases it ran once `stop_ap` had ended the AP, and after the third over a chip that no longer
  answered, so no probe ran it over a running AP; the hardware matrix row "`WiFi.restart` with an
  AP up" covers that.

**WL_ON and the bus lines are the port's.** `cyw43439_pio_spi.zig` holds them (`Pins`), and the
driver cannot reach them: `Bus.SPI` offers only `read`, `write` and `irq_cleared`, and drivers
never import port code ([ARCHITECTURE.md](../../ARCHITECTURE.md)).

**`WiFi.restart(opt)` recovers the chip.** `cyw43439_pio_spi.zig:power_cycle` stops the state
machine, sets CLK and DATA as outputs driven low through the state machine, drives CS high, then
drives WL_ON low for 50 ms and high for 250 ms. `SPI.init` calls it after loading the program.
The next transfer re-enables the state machine in `prep`.

1. The driver aborts any running scan. In station mode it attempts the station leave
   sequence using the bounded restart reply wait below. It warns on failure and invokes the port's
   power-cycle callback regardless of the leave outcome.
2. The callback disables WL_HOST_WAKE, runs `power_cycle` using the existing PIO claim, then
   applies `handle_irq` from the new options.
3. After the callback succeeds, the driver clears the old role and bus state, runs `Bus.init`,
   loads and configures the firmware, and reads the MAC. It preserves an aborted scan outcome.
4. The port enables the interrupt if requested and returns the chip.

A power-cycle error leaves the driver role and undo flags intact and skips bus and firmware
initialization. The station leave can advance the request ID and TX sequence, read new TX
credit, re-arm the IRQ, and change the cached backplane window during F2 discard recovery.
Station events dispatched by the leave still count. A later initialization error leaves
the AP lifecycle reset. Retry recovery with
`WiFi.restart`. `WiFi.spi` starts null and is set once `SPI.init` succeeds. A restart while it is
null returns `WiFiNotInitialized`. A second port `init` after a claim returns
`WiFiAlreadyInitialized`, including after chip initialization fails. `SPI.init` releases its
claims on PIO setup failure so the initial call can be retried.

**First initialization constructs fresh state.** `Cyw43439.init` accepts undefined driver
storage and requires a chip brought to its power-up state. Direct `wifi.zig:init` also accepts
fresh storage with only `bus` assigned and requires that the bus has been initialized for the
new firmware load. The direct-init experiments above exercised an already-running chip.
Use restart for a constructed driver, including one whose first initialization failed.

Re-init can hang: `wifi.zig:init`'s waits for the ALP clock, the HT clock and F2 ready poll with
no bound, so a chip that passes `Bus.init`'s bounded test-register check but never brings its
clocks up blocks `restart` forever (open question 11).

| Port or driver with this chip | Recovery |
| --- | --- |
| rp2xxx `hal.drivers.WiFi` (`Cyw43439`) | `WiFi.restart` |
| rp2xxx `hal.cyw43` and `hal.drivers.CYW43_PIO_Device`, on the older `drivers/src/wireless/cyw43/` driver | its bus cycles WL_ON in `cyw43/bus.zig:init_bus` |

No other port in the tree drives this chip.

### Join outcome

After any required station leave, `join` writes configuration (`mcast_list` .. `set_wpa_auth`),
resets `err`, `join_state` and the event log at the request boundary, then sends `set_ssid`,
which starts the association. A configuration failure returns to idle. Those steps write
configuration only, and the next `join` writes all of it again (what `start_ap` does not rewrite
is in "Configuration left behind"). `set_ssid` itself:

| `set_ssid` outcome | Chip doing | Driver afterwards | `join` returns |
| --- | --- | --- | --- |
| status 0 on matching reply | association request accepted | `station`, `.joining` unless events counted in the wait decided the join | a `JoinPoller` |
| `Cyw43InvalidCommandStatus` | explicit rejection in a reply matching the request ID and command indicates refusal (inference) | Returns to `idle` with `join_state .none` and clears the log and error. | `Cyw43InvalidCommandStatus` |
| unknown (no reply, wrong command, bus or parse error) | may be associating | called in `idle` or `station`: `station`; `event_log`, `join_state` and `err` as the `set_ssid` wait left them (`.joining` unless events counted there decided the join); events decide | the error |

After an unknown `set_ssid`, `join` returns no `JoinPoller`, so the caller watches
`Cyw43439.join_state()` or `is_joined()` while it polls the link (the essential events counted
during the `set_ssid` wait stay counted, so the rest complete the join; `recv_zc` runs
`handle_event`). A join that never resolves stays `.joining`. After its own timeout, the caller
can call `join` or `start_ap`, which first attempt a station leave. `WiFi.restart` recovers the
chip if that leave is rejected or unknown and retries do not resolve it.

If a station join fails, the first error stays in `err` alongside the live `join_state`. Recovery
events can set `join_state` to `.joined` and repair the event log. The sticky error still reaches
`JoinPoller.poll`, `JoinPoller.wait` (including a zero-length wait), `Cyw43439.join_wait`, and
`Cyw43439.recv_zc`. This applies to failures read during the `set_ssid` wait, later ioctl waits,
or ordinary polls. A new join or AP start clears the error at its request boundary or on cleanup after a failure.
Teardown and init clear it on entry.

#### Station event classification

The [Pico SDK driver's `cyw43_ctrl.c`](https://github.com/georgerobotics/cyw43-driver/blob/fa9627e6/src/cyw43_ctrl.c)
at `fa9627e6` ignores transient `auth` statuses. This driver follows that rule. On a
key-exchange timeout during a join, it deliberately omits cyw43-driver's `WLC_SET_SSID`
resend and reports `Cyw43WpaHandshake`. To retry, the caller calls `join` again, which
disassociates first.

| Event | Station action |
| --- | --- |
| `auth` status 0 | Mark authentication successful. |
| `auth` status 2, 5 or 6 | Leave the event log, join phase and sticky error as they were. |
| Other `auth` status | Mark authentication failed using the normal station failure path. |
| `psk_sup` status 0 or 6 | Mark the station keyed. Status 6 is keyed for this event. |
| `psk_sup` status 4, 8 or 10 with reason 15 | The supplicant timed out waiting for key exchange M1, M3 or G1. Mark keying failed. An in-progress join records `Cyw43WpaHandshake` through the normal station failure path. |
| Other `psk_sup` status | Mark keying failed, regardless of reason. |

Both `psk_sup` failure rows use the same code path. The timeout row identifies the
firmware events that trigger a resend in cyw43-driver.

### Command status

`ioctl.zig:CDC_Header.status_ok` accepts only status 0. In the Wi-Fi configuration block
(`country` through `set_band`), `wifi.zig:configure` uses a private `set_var` variant at two call
sites to accept one additional status. `init` calls `configure` after the CLM load.

| Call site | Accepted besides 0 | Reason (measured) |
| --- | --- | --- |
| `wifi.zig:configure`, `apsta 1` | 0xFFFFFFFB | answers 0xFFFFFFFB and is not applied: `apsta` reads 0 after `init` |
| `wifi.zig:configure`, `ampdu_rx_factor 0` | 0xFFFFFFFB | answers 0xFFFFFFFB; whether it is applied was not read back |

A same-ID reply that names a different command returns `Cyw43UnexpectedCommand`. It gives
no outcome for the requested operation. Only a matching nonzero status that the driver does
not tolerate maps to `Cyw43InvalidCommandStatus`.

Every other init command answered 0 on the bench probe. Outside these two call sites,
0xFFFFFFFB returns `Cyw43InvalidCommandStatus`. Any additional exception requires a measured
reason at the specific call site, through the same private variant. See open question 9 for
alternatives that would change the chip configuration.

### Configuration left behind

Teardown restores the mode (AP, BSS), not configuration. The settings each sequence writes and the
other does not rewrite stay in the chip until something writes them again:

| Written by | Not rewritten by | Settings | Effect |
| --- | --- | --- | --- |
| `start_ap` | `join` | `2g_mrate` (11 Mb/s), `set_channel`, `bsscfg:ssid` | `join`'s `set_ssid` replaces the SSID and the station follows its AP's channel; the effect of `2g_mrate` on a later station is unmeasured (open question 5) |
| `join` | `start_ap` | `mcast_list`, `bsscfg:sup_wpa`, `bsscfg:sup_wpa2_eapver`, `bsscfg:sup_wpa_tmo`, `set_infra 1` | an AP started after a join runs with the station supplicant settings still written; effect unmeasured (open question 5) |

Each sequence writes its role's security settings before activation. `join` uses
`set_wsec` and `set_wpa_auth`. AP setup uses `bsscfg:wsec` and `bsscfg:wpa_auth`. Both set
`set_auth` and `mfp` and send a passphrase only for secured networks. Rollback tests check
the mode inverses.

### Field ownership

| Field | Written by | Read by | Guard |
| --- | --- | --- | --- |
| `role` | `begin` sets `station` or `access_point`. Teardown enters `ap_teardown`. `reset_join_state` ends teardown or clears a failed join to `none`. Init and restart reset to `none` as described in Recovery. | `handle_event`, entry checks, `join`, `start_ap` and restart (whether to send `WLC_DISASSOC`), `recv_zc` | one foreground context |
| `ap_undo` | `start_ap` (set before each mode step), teardown (cleared per "Inverse outcomes") | teardown, `start_ap` | one foreground context |
| `join_state` | `begin` and the `set_ssid` and `bss 1` request resets set `.joining`. `handle_event` updates it. Role cleanup and teardown entry set the resulting phase. | `recv_zc`, `send_zc`, `read` (IRQ re-arm), `JoinPoller` | one foreground context |
| `event_log` | `handle_event` updates it. `join` and `start_ap` replace it at the `set_ssid` and `bss 1` requests. Role cleanup and teardown entry clear it. | `handle_event`, `JoinPoller` | one foreground context |
| `err` | `handle_event` latches the first failure when a station moves from `.joining` to `.disjoined`. The `set_ssid` and `bss 1` request resets, role cleanup and teardown entry clear it. | `JoinPoller`, `cyw43439.zig:recv_zc` | one foreground context |
| Scan slot | `scan` installs the running slot before the request and resets it to an empty failed slot on error. `handle_event` updates it according to the scan outcome rules. Admitted role changes, AP teardown via `stop_ap`, and restart abort a running scan. Accessors drain the results and the pollers share the slot's BSSID history. | `ScanPoller`, `Cyw43439.scan_result` | one foreground context |
| `station_leave_event` | The foreground helper arms the latch after writing `WLC_DISASSOC` when the queue drained and clears it on exit. `handle_event` sets it on a qualifying disconnect event. | station leave helper | one foreground context |
| `response_wait` | Station leave, AP setup and AP teardown install the AP wait. Their `defer` restores the default wait. | `response_poll` | one foreground context |
| Driver state on init and restart | First init assigns defaults before I/O. Restart aborts the scan before the callback and replaces the defaults after power cycling succeeds, preserving the bus pointer and the aborted outcome. | | one foreground context |
| `Cyw43439` `bus`, `wifi`, `mac` | `Cyw43439.init` assigns defaults before `Bus.init`. Restart resets them after the power-cycle callback succeeds. Both read the MAC after firmware setup. | driver I/O and caller access to the MAC | one foreground context |
| `WiFi.spi` (`?SPI`, null until claimed), `WiFi.handle_irq` | `WiFi.init` (claims once); `WiFi.restart` (`handle_irq` only) | `WiFi.restart`, the SPI vtable, the interrupt helpers | one foreground context |

`begin` sets `role` and sets `join_state` to `.joining` so `read` keeps re-arming the interrupt
while the chip answers. It aborts the scan and reads no packets. From `station`, the leave helper
also aborts the scan before sending `WLC_DISASSOC`. Entering `ap_teardown` clears `event_log` and `err` and sets
`join_state` to `.none`, so the link reports down and `Cyw43439.send_zc` returns `LinkDown`.
An unknown `set_ssid` keeps the log, state and error recorded by the wait. A rejected `set_ssid`
or a configuration failure clears the log and error and leaves `idle`.

### Events × phases

`response_poll`, `poll` and `recv_zc` hand every event packet to `handle_event`.
The same event rules apply during and between waits.

| Event | `idle` | `station` | `access_point` | `ap_teardown` |
| --- | --- | --- | --- | --- |
| `link` | dropped | counted; a successful link-down also sets the armed leave latch | counted; a drop sets no `err` | dropped |
| `auth`, `psk_sup`, `set_ssid` | dropped | apply the station event rules above; `set_ssid` records success or failure | ignored. The `bss 1` boundary marks all three done. | dropped |
| `deauth_ind` | dropped | fails `auth` | ignored (one per departing station) | dropped |
| `assoc`, `reassoc`, `join` | dropped | counted | counted | dropped |
| `disassoc`, `disassoc_ind` | dropped | counted; success also sets the armed leave latch | counted | dropped |
| `escan_result` | a partial result needs a matching ID and valid payload. A terminal status ends the running scan if the ID matches or the header is unreadable | same | same | same |
| control reply with an earlier id | logged by `poll`/`recv_zc`; skipped by a wait | same | same | same |
| data frame read by `recv_zc` | delivered (link down) | delivered | delivered | dropped quietly; `recv_zc` continues draining |
| data frame read by `poll` (also run by `ScanPoller.poll`) | dropped and logged at `warn` unless `join_state` is `.joining` | same | same | same |
| data frame during a wait | dropped quietly | same | same | same |

A `link` event during the `bss 1` wait can bring the AP link up before the reply arrives.
`recv_zc` skips teardown data and empty data payloads and continues until it gets a deliverable
frame or the chip queue is empty. `read` re-arms the interrupt on drain when `join_state` is
other than `.none`. Scan polling reads the chip from the foreground, including in teardown.

Every read path distinguishes a pending F2 frame with zero reported length from an empty queue.
It discards each such frame via `FRAME_CONTROL` and rereads gSPI status. A single read can
discard at most `f2_discard_limit` (1,000) consecutive frames. If the next status still reports
a pending zero-length frame, the driver re-arms WL_HOST_WAKE and returns
`Cyw43F2RecoveryExhausted`. The next foreground read gets a fresh discard budget. The Pico IRQ
example keeps running on this error and polls on the next Wi-Fi wake. An ioctl interrupted by
the error has an unknown outcome.

After a discard or receive, the updated pending bit governs the normal IRQ re-arm on drain,
including when parsing a received frame fails. The availability and length fields are separate.
[CYW43439 datasheet 002-30348, Table 5](https://www.mouser.com/datasheet/2/196/Infineon_CYW43439_DataSheet_v05_00_EN-3361555.pdf)

Frame discard uses the upstream recovery write. The local discard bound uses the same number
as upstream's gSPI status retry budget.
[cyw43 gSPI receive path](https://github.com/georgerobotics/cyw43-driver/blob/dd7568229f3bf7a37737b9e1ef250c26efe75b23/src/cyw43_ll.c#L991-L1010)

**Pending packets on a role change.** From station, `join` and `start_ap` dispatch queued
events before writing `WLC_DISASSOC`. From idle, their first read is in the first ioctl
wait. The scan is already aborted, and the `set_ssid` or `bss 1` reset erases the effects of
earlier join events. Waits drop data frames and skip replies with earlier IDs. A bus or parse
error during an ioctl wait leaves the command outcome unknown.

Disconnect events carry no operation identity. There is a gap between observing an empty
queue and writing the request. A later link-down or `deauth_ind` during a new
`set_ssid` wait can cause `.disjoined` and a recorded error, which receive reports until the
next role boundary or cleanup (open question 10). A stale link-down during or after the
`bss 1` wait sets the AP link down. The AP emits no sticky error, and its link state reflects
the latest link event. The hardware matrix checks the order and the resulting link state.

### Scan outcome

Each `escan` request sends a 16-bit `sync_id`. Scan events can carry the ID in a
little-endian result header. The [Broadcom host driver's
`brcmf_cfg80211_escan_handler`](https://fuchsia.googlesource.com/fuchsia/+/a632895bf68a41b350511173734aad64de8872c7/src/connectivity/wlan/drivers/third_party/broadcom/brcmfmac/cfg80211.cc#2722)
validates that field before dispatching partial and terminal events. The [firmware simulator's
`EscanComplete`](https://fuchsia.googlesource.com/fuchsia/+/0ad5345bb3aaaa577e3d86c149896e8675abd482/src/connectivity/wlan/drivers/third_party/broadcom/brcmfmac/sim/sim_fw.cc)
models a terminal event as a header carrying the request's ID with zero BSS entries. The Pico 2 W
matrix checks this inference on the CYW43439 firmware.

The declared length and the bytes received must both cover the escan header before the driver
reads the ID. A readable ID that differs from the running request's ID causes the driver to
ignore the event, even if bytes are missing after the header. A terminal event without a
readable header cannot be correlated, so it applies to the current running scan. A `partial`
result requires a matching ID and a valid, complete payload. The driver drops malformed
results, including those with an SSID length greater than 32 bytes.

`partial` keeps the scan running, and `success` completes it with `.success`. The statuses
`abort`, `newscan`, `newassoc`, `ccxfastrm`, and `cs_abort` complete it with `.aborted`.
Other status codes, including unrecognized values, complete it with `.fail`.

The slot is set to `.running` before the request and immediately replaces any unread results
from a previous scan. Events read during the wait can already complete the new scan. If the
request fails, the slot becomes `.fail` and its results are discarded. Events are ignored
while the slot stays failed. Once another scan starts, the driver still rejects events with
readable mismatched IDs. A delayed terminal event from a previous request without a readable
header can finish the new scan before it produces results. The ID increments modulo 65536.
First initialization starts with ID zero. Restart resets the ID after the power cycle succeeds.

An admitted `join` or `start_ap`, or `stop_ap` in `access_point` or `ap_teardown`, marks a
running scan `.aborted` before reading packets. Its queued results remain readable. Restart
aborts the scan before calling the power-cycle callback, clears the queue after that callback
succeeds, and retains the aborted outcome until a new scan replaces it.

A four-entry FIFO retains partial results through completion, including multiple results read
during a command wait. `ScanPoller.poll` returns true while the scan runs or has unread results.
`ScanPoller.result` consumes queued results with BSSID deduplication. `Cyw43439.scan_result`
consumes the next result directly. Result SSID slices borrow storage from the driver. If a burst
fills the FIFO, the queued entries remain available, and once they are drained the scan poller
returns `Cyw43ScanResultsOverflow` to indicate that additional results could not be retained.

### Entry points × phases

**ScanPoller and JoinPoller follow the current operation.** Every scan poller reads the same
current scan slot. In station mode every join poller reads the current join. A later call can
replace the operation while a retained poller still refers to the driver.

The `access_point` and `ap_teardown` columns are the states between calls: no entry point runs
inside `start_ap`, `join` or a teardown (single foreground context, and `handle_event` during a
wait calls none). A power-cycle callback drives hardware without re-entering the driver. After
an init error the driver holds the reset state (`idle` column), and restart is the recovery
entry point. The scan abort and host reset are private steps of their owning operations.

| Call | `idle` | `station` | `access_point` | `ap_teardown` |
| --- | --- | --- | --- | --- |
| `join`, `Cyw43439.join` | runs | requires a successful leave ioctl, then waits up to the event budget before configuring (see "Leaving a station association") | `error.Cyw43ApActive`, no ioctl | `error.Cyw43ApTeardownPending`, no ioctl |
| `Cyw43439.join_wait` | runs | same leave requirement as `join` | `Cyw43ApActive` | `Cyw43ApTeardownPending` |
| `JoinPoller.poll`, `.wait` (a poller from an earlier `join`) | `false`; `wait` returns `Cyw43JoinTimeout` | follows the current join, reports a recorded failure and reads packets only while joining | `error.Cyw43JoinSuperseded` | `error.Cyw43JoinSuperseded` |
| `start_ap` | runs | requires a successful leave ioctl, then waits up to the event budget before configuring the AP | `Cyw43ApActive`, no ioctl | `Cyw43ApTeardownPending`, no ioctl |
| `stop_ap` | success, no ioctl and scan continues | success, no ioctl and scan continues | aborts a running scan and enters teardown | aborts a running scan and resumes at the first set flag |
| `scan`, `Cyw43439.scan` | starts a scan, replacing the current scan slot | same | same | same |
| `ScanPoller.poll` | checks the current slot and reads a packet only if the scan is running and there are no queued results or pending overflow to report | same | same | same |
| `poll`, `recv_zc` | runs; events as above | runs; `Cyw43439.recv_zc` reports a recorded join error after a successful receive call | runs | runs; `recv_zc` drains past dropped data and returns zero length only when empty |
| `Cyw43439.send_zc` | `LinkDown` | requires `.joined` and TX credit, returning `LinkDown` or `OutOfMemory` respectively | same as station | `LinkDown` |
| `wifi.zig:send_zc` | raw send, caller checks join state and credit | same | same | same |
| `connected`, `is_joined`, `join_state` | false, `.none` | current | current | false, `.none` |
| `set_var`, `set_cmd`, `get_var` | runs, untracked; status 0 only | same | same | same |
| `Cyw43439.init`, direct `wifi.zig:init` | fresh storage and powered-up chip only (direct init also requires an initialized bus) | use restart | use restart | use restart |
| `Cyw43439.restart`, `wifi.zig:restart` (driver recovery) | constructed driver only, including after init failure. Abort a running scan before the power-cycle callback. Callback error preserves the role and skips bus and firmware initialization. Callback success resets to idle, clears the scan ID and queue, and preserves an aborted scan outcome before reinitialization. | same, with a best-effort leave regardless of link state. The leave can update station events, counters, IRQ and cached bus window before the callback. | same as idle | same as idle |
| `WiFi.restart` (port) | with a PIO claim, invokes driver recovery with the port power sequence. Otherwise `WiFiNotInitialized`. | same | same | same |
| `WiFi.init` (port) | claims PIO and initializes when `spi` is null. With an existing claim returns `error.WiFiAlreadyInitialized`, including after chip init fails. | `error.WiFiAlreadyInitialized` | same as station | same as station |
| `WiFi.disable_irq_if`, `WiFi.disable_irq` (port) | runs: masks the WL_HOST_WAKE interrupt (`disable_irq_if` only when it is the trigger); reads or writes no driver state; with `spi` null, nothing to mask (`disable_irq_if` returns false) | same | same | same |
| `gpio_out`, `read_mac` | runs an ioctl wait and dispatches events as above | same | same | same |
| `gpio`, `gpio_enable`, `gpio_toggle`, `gpio_put`, `Pin.*`, `log_read`, `has_credit`, `take_scan_result`, `scan_result`, `ScanPoller.result`, `.state`, `link` | runs | runs | runs | runs |

Argument errors (`InvalidSsid`, `InvalidPassphrase`, `InvalidChannel`) come first in every phase
and change nothing. `stop_ap` returns the error of the inverse that stopped it: a rejected
inverse gives `Cyw43InvalidCommandStatus`; an unknown one gives `Cyw43NoResponse`, `Cyw43UnexpectedCommand`, or the bus and
parse errors `response_poll` passes up from `read` (`Cyw43SdpInvalidBusLen`,
`Cyw43SdpInvalidNotBusLen`, `TooBig`, `Cyw43ReceiveBufferTooSmall`, `Cyw43F2RecoveryExhausted`).
`stop_ap` with no AP (in
`idle`, in `station`, and after a teardown that finished) succeeds and sends nothing: there is
nothing of the driver's to undo, and an error would make a caller's unconditional cleanup fail.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| ioctl response wait | `ioctl.response_wait` | `ioctl.zig` constant; no source cited | `join`, `scan`, init |
| ioctl response wait in station leave, AP setup and teardown | `ioctl.ap_start_response_wait` | `ioctl.zig` comment: upstream reports slow answers "after a WPA3 passphrase in AP mode"; not measured here | `WLC_DISASSOC`, AP setup, rollback, `stop_ap` |
| AP settles | 10 ms after each successful step, plus the passphrase settle on open networks where that step is skipped. Secured networks wait an additional 100 ms before sending the passphrase. | carried from the upstream sequence with no source cited | AP setup and teardown |
| Station queue drain and disconnect settle | at most 32 reads before the request. After status 0, up to `ioctl.ap_start_response_wait` (32 sleeps of 10 ms, 33 polls including the final boundary check). An observed event can end the settle early. | the probe saw disconnect events within tens of ms of a leave from an association, and status 0 without a second disconnect event on a repeated leave. The limit reuses the AP wait. | `join` and `start_ap` from `station`, station restart |
| Best-effort leave before restart | Existing 32-read drain, 320 ms idle reply budget and up to 320 ms disconnect settle. The reply wait also ends after 32 received packets without a matching reply. | Station leave budget above; the additional packet limit bounds work when traffic continues. | `WiFi.restart` from `station` |
| WL_ON low time, settle after WL_ON high | 50 ms low, 250 ms after high | `cyw43439_pio_spi.zig:power_cycle`, carried from embassy's cyw43-pio; no source cited | `WiFi.init` and `WiFi.restart` |

Teardown uses the AP wait as a conservative choice. The comment covers only answers after a WPA3
passphrase, and nothing has measured teardown
answers. A `stop_ap` can time out on at most one inverse because teardown stops at the first
error. A failed AP configuration and its rollback can each time out once. Successful steps
can also spend time waiting for replies and settling.

`recv_zc` reads until a deliverable frame or an empty queue. During AP teardown it drains
the entire pending queue. Ordinary `response_poll` calls advance their idle count only when no
packet is pending (`wifi.zig:response_poll`). The restart leave reply wait also
limits received packets. While stations send traffic to an AP, an ordinary wait has no wall-clock bound, during a teardown
too. The driver has no clock (`Bus` offers only `sleep_ms`); a wall-clock bound needs one and is
outside #47 (open question 3). The separate disconnect event wait counts every unsuccessful poll,
including polls that consume other packets. No value here has a datasheet source (open question 7).

### Spec rules

No new rules. The AP sequence is firmware behavior, not a standard; the SSID and passphrase
limits (IEEE 802.11 Annex J.4) are covered by `check_credentials`.

## Verification

### Host tests

`zig build test` in `drivers/` runs the lifecycle cases in `wifi.zig` and `cyw43439.zig`. The
scripted SPI fake checks wire requests, state at request time, idle wait duration, and state after
each call. It sends successful and rejected replies, malformed packets, mismatched commands, late
replies, events, and data frames. Recoverable command and parse failures log warnings. The Zig
test runner fails any test that logs at error level.

| Coverage | Tests |
| --- | --- |
| Strict ioctl status and mismatched replies during init | "only init's apsta and ampdu_rx_factor tolerate 0xFFFFFFFB"; "a wrong command reply does not report an invalid country" |
| Open, WPA2 and WPA3 AP setup payloads, undo flags before writes, AP wait and step settles | "start_ap sends the AP setup sequence without apsta"; "start_ap rolls back rejected and unknown mode steps" |
| Rollback before and after AP enable, both BSS enable outcomes, pending rollback and resumption | "start_ap rolls back rejected and unknown mode steps"; "a rejected bss 0 stays pending"; "a failed rollback refuses role changes until stop_ap completes it" |
| Exact inverse order and settles, quiet wait data drops, rejected and malformed inverses, wrong command, and late reply handling | "stop_ap sends bss 0 and set_ap 0 only and drops wait events and data"; "stop_ap resumes at the first inverse without a successful reply"; "a late reply does not complete an inverse" |
| Idle and station stops, argument precedence, AP refusals, and older join pollers | "stop_ap with no access point sends nothing"; "argument errors come first in every phase"; "join and start_ap refuse a running access point"; "a join poller is superseded by an active or tearing down AP" |
| Pending teardown ignores join events and drains data quietly, and a completed teardown leaves no join state | "join events during pending AP teardown are ignored"; "recv_zc in AP teardown returns empty only when drained"; "a finished AP teardown leaves no join state behind" |
| Two consecutive unusable F2 frames, exhaustion at the discard bound, IRQ re-arm with a packet pending, and retry. Covers receive, teardown, foreground poll, ioctl waits and scan pollers. | Scripted F2 recovery tests in `wifi.zig` |
| Strict status and init-only exceptions | "only init's apsta and ampdu_rx_factor tolerate 0xFFFFFFFB"; "a 0xFFFFFFFB reply fails a raw set_var"; "init's tolerant set_var accepts only 0 and 0xFFFFFFFB"; the `set_ap 1` status cases in "start_ap rolls back rejected and unknown mode steps" |
| Join rejection, unknown outcome, and retained events or error | "unknown set_ssid follows WPA2 and open station events"; "essentials counted in a set_ssid wait with no reply stay counted"; "a failed set_ssid wait keeps a disjoin and its error"; "a malformed answer to set_ssid leaves the join unknown"; "a wrong command reply to set_ssid leaves the new association unknown"; "a rejected set_ssid or earlier join failure resets a join from idle"; "a failed join after confirmed disassociation returns to idle" |
| Station leave ordering, best-effort settle, and failure before configuration | "join from station leaves before configuring an associated chip"; "start_ap from station disassociates first"; "station leave drains old disconnect and reconnect before writing"; "station leave uses the full settle if traffic prevents a queue drain"; "station leave checks the final interval and proceeds if no event arrives"; "station leave failures preserve state and send no configuration" |
| AP setup after the station leave sequence | "start_ap erases events recorded before bss 1"; "an AP start that fails after disassociation tears down to idle" |
| A single event path, reset at the role request, and events ahead of the reply | "raw, GPIO and escan waits all dispatch station events"; "an escan result during a raw wait updates scan state"; "join erases events recorded before set_ssid"; "start_ap erases events recorded before bss 1"; "station events count from the set_ssid request for WPA2 and open"; "AP link events count from the bss 1 request"; "data frames in a scan wait while joined are dropped quietly" |
| Foreground polling suppresses unexpected-data warnings during a join | "poll drops data quietly while joining and warns once joined" |
| Scan completion, queued results and overflow | "a terminal escan event during the escan wait finishes its poller"; "escan classifies every status and correlates every readable header"; "the poll-then-result loop delivers a scan result before completion"; "scan drains queued results in order before reporting overflow" |
| Firmware ID filtering and wrap, retained pollers, malformed results and scan failures | "escan rejects readable stale IDs across wrap"; "escan ignores an SSID longer than 32 bytes"; "a failed escan discards results and ignores events while stopped"; "after unanswered escans a new scan rejects readable stale IDs but accepts headerless completion" |
| Sticky join errors before the reply and after recovery | "an accepted set_ssid surfaces a join failure received before its reply"; "Cyw43439.join_wait surfaces a failure received during set_ssid"; "a recorded join failure wins over recovery in set_ssid and later waits"; "join_wait reports the same failure as receive after recovery in set_ssid" |
| Transient authentication statuses and key-exchange timeout classification | Script statuses 2, 5 and 6 before and after successful auth, then complete the join and check receive link up. Check terminal auth failures and supplicant failures. For statuses 4, 8 and 10 with reason 15, check that the join reports `Cyw43WpaHandshake` and issues only the original `set_ssid`. |
| Restart disassociation | In station mode, script success, rejection, missing reply and sustained unrelated packets. Check that queued link-up or link-down is dispatched before the leave write, that the leave reaches the chip before the power-cycle callback, and that the callback runs even if leave fails. Check that idle, AP and AP teardown skip disassociation. |
| Role changes abort scans before I/O; rollback clears AP link state | "role changes abort the running scan before reading any packets"; "AP rollback clears link state and keeps the scan aborted" |
| AP wait restoration and event dispatch after failure | Lifecycle failure tests check the default wait and send a scan completion and station deauthentication through a subsequent raw wait |
| First init writes fresh storage before I/O; restart aborts before power cycling and retains the outcome after the restart reset | "direct wifi init writes fresh storage before checking the watermark"; "Cyw43439.init writes fresh storage before Bus.init"; "restart aborts the scan before a failed power cycle"; "restart failing in Bus.init leaves the reset state and aborted scan"; "a retained poller follows the next scan after the restart reset" |

### Hardware matrix

Run on a Pico 2 W with `examples/raspberrypi/rp2xxx/src/net/access_point.zig` extended as needed.
Verify the AP from another device and use a WPA2, protected-management-frame-capable ESP SoftAP
for station tests. The bench probe results above predate the lifecycle changes. The matrix also
covers PIO allocation and power-cycle behaviour on the target.

| Run | Shows |
| --- | --- |
| `init`, then `scan` twice | `init` succeeds with only the two tolerated statuses. Partial results and terminal events with readable headers carry the matching sync ID. Verify that results arrive and each poller finishes, including when firmware sends a terminal event without a readable header. |
| Start a scan before `join`, `start_ap`, `stop_ap` with an AP, and `WiFi.restart` | The retained poller shows `.aborted`. A late completion leaves the aborted slot unchanged. Starting another scan replaces the slot, and the retained poller follows it. |
| `start_ap` open, then `stop_ap`; the same for `wpa2_psk` and `wpa3_sae`; then `start_ap`, `stop_ap`, `start_ap`, `stop_ap` with nothing between | each AP is seen in a scan with its security, `is_joined()` is true after each `start_ap`, a client gets a DHCP lease or a TCP echo reply from it, and it is gone after `stop_ap` |
| `start_ap` with `wpa_psk`, then `stop_ap` (no peer needed) | every command's status is recorded; the AP is seen in a scan with its security |
| the owner's case on the chip: raw `set_cmd(.set_ap, 1)`, raw `set_ap 0`, then `start_ap` | the AP is seen |
| `join` WPA2 | `.joined`, and a DHCP lease from the SoftAP (strict status over `join`'s commands) |
| Join WPA2 on PMF-capable and PMF-disabled ESP SoftAPs and try joining an unreachable AP | Record deciding events and DHCP outcomes. Transient `auth` leaves the join active. As in cyw43-driver, a later firmware `set_ssid` failure or the join wait timeout decides the unreachable-AP case. A `join` failure event is recorded in the event log. A key-exchange timeout reports `Cyw43WpaHandshake` and sends only the original `set_ssid`. |
| Restart while associated, then join each SoftAP again | Record `WLC_DISASSOC` before power-down, its reply and the AP's leave log, followed by the new join outcome and DHCP. |
| `join` open, as `examples/raspberrypi/rp2xxx/src/net/scan.zig` joins | `.joined` with no `psk_sup` event, and a DHCP lease |
| `join` again over the joined station | the first ioctl is `WLC_DISASSOC`; the SoftAP logs leave reason 8; a disconnect event precedes configuration, `mfp` answers 0, and the new join ends `.joined`; record late disconnect events and whether they affect the new join (open question 10) |
| `join`, `start_ap`, `stop_ap`, `join` at once | `WLC_DISASSOC` answers 0 and the SoftAP logs the station leaving at `start_ap`; the AP is seen, `is_joined()` is true after `start_ap`, and a client gets a DHCP lease or a TCP echo reply; the order of the old association's link-down and the AP's link-up events is recorded; `idle` after `stop_ap`; the second join ends `.joined` within one join timeout |
| Repeated leave: join, send raw `WLC_DISASSOC`, and drain its events while retaining the station role. Then call `start_ap`, or repeat from a fresh join and call `join`. | Record the second `WLC_DISASSOC` status and events. If it answers 0 with no event, configuration starts after the settle budget. Check AP visibility or station association as appropriate. |
| `join` to an absent SSID (ends `Cyw43SetSsid`), then `start_ap` | record the `WLC_DISASSOC` status and any disconnect event with no association; AP configuration proceeds after a status 0 and best-effort settle |
| `join` to an absent SSID with `wpa_psk`, and again with `wpa3_sae` (no peer needed) | every `join` command's status is recorded; each ends `Cyw43SetSsid` |
| `gpio_out` once | the status of `gpioout` is recorded |
| `WiFi.restart` with an AP up | After restart the AP is gone from a scan, and a following `start_ap` is seen. |
| `WiFi.restart` with an AP up, repeated more times than the PIO has state machines | each time the AP is gone and a following `start_ap` is seen, so no state machine or program space leaks |
| `WiFi.init` a second time | `WiFiAlreadyInitialized`; the AP or station already up keeps running |
| `WiFi.restart` before any `WiFi.init` | `WiFiNotInitialized`; nothing claimed; a following `WiFi.init` succeeds |

The hardware runs cannot inject failures; the host tests cover those.

## Prior art

- [ESP Wi-Fi handle](esp-wifi-handle.md): a failed `init` rolls back the driver itself and returns
  `WifiRollbackPending` only when that rollback fails (`port/espressif/esp/src/hal/radio/wifi.zig`,
  the two init backends); a failed `deinit` keeps ownership, a retry resumes at the stage that
  failed, and `ESP_ERR_WIFI_NOT_INIT` from a retried driver deinit counts as done
  (`wifi.zig:deinit` doc comment, `osi.zig:WifiShutdown`). This design reuses the first two:
  rollback inside `start_ap` with a distinct error when it fails, and a resumable teardown. It
  needs no "already undone" status, because the CYW43439 inverses answer 0 in the already-undone
  states measured. It differs in what it records: the ESP handle reads the mode from the blob
  (`Wifi.get_mode` calls `esp_wifi_get_mode`), while the CYW43439 driver records which steps it
  sent; the reads exist (`apsta`, `bss`, and `WLC_GET_AP` outside apsta mode), but with idempotent
  inverses a read would only save an ioctl that cannot fail the teardown.
- `port/espressif/esp/src/hal/radio/wifi.zig:Wifi.apply` validates the whole configuration before
  `set_mode_unclaimed` changes the mode, as `start_ap` checks its arguments before its first
  ioctl.
- `port/espressif/esp/src/hal/radio/wifi.zig:Wifi.stop` makes a connected or connecting station
  leave its AP first (`disconnect`, reason 8 `WIFI_REASON_ASSOC_LEAVE`) before it stops, as
  `join` and `start_ap` send `WLC_DISASSOC` and allow time for a disconnect event before configuring.
  The role request reset erases events recorded during disassociation.
- `port/espressif/esp/src/hal/radio/ieee802154.zig:Radio`: teardown that cannot fail once it starts
  needs no pending state, as [ESP Wi-Fi handle](esp-wifi-handle.md) notes.
- The AP ioctl sequence comes from upstream ZigEmbeddedGroup/microzig#1147. The code it was
  derived from is not in this tree, so no failure handling from it is cited here.

## Shared patterns

- [Network and lwIP](network.md): the single foreground context and the link handoff.

## Evidence

"What the chip answers" records the bench probes on Pico 2 W. The host tests in "Verification"
exercise the driver contract using scriptable SPI replies. The hardware matrix lists the checks
for the integrated implementation.

## Open questions

- 3. A wall-clock bound on ioctl waits under traffic needs a clock in `Bus`.
- 5. Configuration left behind across roles (`2g_mrate` for a station and the supplicant settings
  for an AP) has unmeasured effects.
- 7. The timing budget values have no datasheet source.
- 9. Removing `apsta 1` and `ampdu_rx_factor 0`, or bracketing them with `down` and `up`, needs
  its own hardware run of AP and station modes. The current sequence keeps `apsta` at 0.
- 10. A probe joined successfully after explicit disassociation and its events. The
  integrated matrix checks whether a later link-down or `deauth_ind` reaches `set_ssid` or
  `bss 1` after the first qualifying disconnect event. A repeated leave recorded no second
  disconnect event after the previous one was drained. The matrix repeats that sequence for both calls.
- 11. The clock and F2-ready polls in `wifi.zig:init` need bounds or a datasheet guarantee.
