# SAMD21 USB device

Covers: port/microchip/samd21/src/hal/usb.zig, port/microchip/samd21/src/hal/usb_model.zig, port/microchip/samd21/src/hal/usb_tests.zig, examples/microchip/samd21/src/usb_cdc.zig, examples/microchip/samd21/src/usb_self_test.zig, examples/microchip/samd21/src/usb_test_function.zig, examples/microchip/samd21/scripts/usb_self_test.py, examples/microchip/samd21/src/usb_console.zig, examples/microchip/samd21/src/console_commands.zig, examples/microchip/samd21/scripts/self_test_console.py, examples/shared/bootloader_request.zig

Citations are those of [`samd21.md`](samd21.md): "DS" is the data sheet DS40001882L, "ER" the silicon errata
DS80000760M, both for device variant A. "USB" is the USB 2.0 specification. "The shared document" is
[`usb-device.md`](usb-device.md). Where the controller does something else than the data sheet says, or something that it
does not say, the text says so, and the [self-test](#the-self-test) checks it on a board.

## Purpose

A full-speed device driver behind the shared `DeviceInterface`, and with it:

- `usb_cdc`, a serial echo that returns to the bootloader when the host closes the port at 1200 baud;
- a console for the self-tests, over which the host can abort a running test or send the board back to its
  bootloader;
- a self-test of the driver with a script for the host.

It does not offer host mode, isochronous endpoints, double banks, multi-packet transfers, link power management,
or standby while the bus is suspended.

## Code map

In `port/microchip/samd21/src/hal/usb.zig`:

- `Polled(config)`: `init()`, `poll(controller)`, `leave(controller)`, `stop()` and the `DeviceInterface`.
  `config` has the highest endpoint number and `dispatch`, which is `.foreground` or `.interrupt`.
- `Device(IO, config)`: the state machine. `IO` makes single register and descriptor accesses and reads the
  time, so that host tests run it on a model of the controller.
- `interrupt`: for the `USB` vector. `wake_at_next_frame()`: one more pass at the next start-of-frame, for a class
  that waits for a time. Both are compile errors with `.foreground`.

`usb_model.zig` is the model of the controller and of a host, and `usb_tests.zig` has the tests on it.

In `examples/microchip/samd21/src`: `usb_cdc.zig`. The watch for the 1200-baud close is
`examples/shared/bootloader_request.zig`, which the Circuit Playground Bluefruit's examples use too.
`usb_self_test.zig` is the self-test, `usb_test_function.zig` its two USB functions, and
`../scripts/usb_self_test.py` its other half on the host. The self-tests' console is `usb_console.zig` (the device,
its handler, quiet windows, leaving) on top of `console_commands.zig` (lines, commands and the bound on input, with
host tests), and `../scripts/self_test_console.py` drives it.

## Invariants

- **One owner for each bank.** `BK1RDY` set or `BK0RDY` clear gives the bank, its buffer and its descriptor to
  the controller. The CPU writes them only while it has them back: after a completion, or after a
  [withdrawal](#withdrawal) and its guard.
- **No arm outlives its SETUP.** The controller withdraws EP0's arms when it takes a SETUP. The driver withdraws
  an arm that it wrote after a newer one, before the host's next token can meet it.
- **No OUT bank of a data endpoint opens inside a SETUP dispatch.** A listen of that time is kept, and the bank
  opens when the dispatch has returned. So a listen that replaces a retired one gets no packet that the host sent
  before it saw the status of the request.
- **No OUT bank is open while its endpoint is halted.** The same holds for a listen of that time, until the clear.
- **EP0 is armed only with interrupts masked**, from the first look for a newer SETUP to the withdrawal.
- **`GNAK` is never set.** The host loses a request whose SETUP meets it.
- **One dispatch context.** Everything in core and in the classes runs either in the foreground or in the USB
  interrupt, fixed when the image is compiled. The other side keeps the interrupt out while it touches a class.
- **Bus clock before generic clock.** A register read with the generic clock running and the bus clock off can
  freeze the bus (ER 1.5.1). `clocks.enable_bus` runs first, and `disable_bus` last.
- **`PCLKSR` and the DFLL's status are never read** in this clock mode (ER 1.2.3, DS 17.6.7.2.2).
- **No standby while the device is attached.** `init` holds one off before the pull-up, and whatever stops the device
  releases it as its last step: `stop`, an `init` that fails, a restart that fails ([low power](samd21-low-power.md#holds)).
- **The bootloader is entered from outside the driver.** `board.reset_to_bootloader` does not know about USB.
  Whoever calls it stops the device first.

## Hardware use

### Descriptors, banks and buffers

Each endpoint number has a 32-byte descriptor in RAM with two banks (DS 32.13 to 32.15). `DESCADD` and each
bank's `ADDR` need 4-byte alignment (DS 32.8.5, 32.14). Bank 0 serves OUT and SETUP, bank 1 serves IN.

- **Single bank per direction.** A double bank takes the opposite direction of the same number (DS 32.6.2.11),
  and core handles one packet per endpoint at a time.
- **No multi-packet transfers.** Core hands over single packets and decides about every zero-length packet
  itself. So `AUTO_ZLP` is 0. For IN, `BYTE_COUNT` is the length, 0 included, and `MULTI_PACKET_SIZE` is 0. For
  OUT, `BYTE_COUNT` is 0 and `MULTI_PACKET_SIZE` is the size of the buffer, since it must be a multiple of
  `SIZE` (DS 32.6.2.8, 32.15.2) and a transfer ends when the two are equal or at a short packet. The length that
  a class listens for is kept in software. `PCKSIZE` is written whole before each arm.
- **The driver owns all buffers.** Each is word-aligned and as long as `PCKSIZE.SIZE` says: 8, 16, 32 or 64
  bytes, the maximum packet size rounded up. The controller drops bytes beyond that size, and writes CRC bytes
  only where a shorter packet leaves room (DS 32.6.2.6, 32.6.2.7), so nothing is written past a buffer. A packet
  longer than the endpoint's own maximum but within the rounded size is a host error; the driver treats it like
  an overrun.
- **RAM:** 32 bytes of descriptor and two buffers of 64 bytes for each endpoint number. EP0 and a serial port
  use numbers 0 to 2, which is 480 bytes. All eight numbers would take 1280.

`QOSCTRL` gets level 3 for both fields. The data sheet contradicts itself on the reset value (DS 32.8.3), and a
late memory access underruns an IN packet (`RAMACER`, DS 32.6.2.2).

### Withdrawal

A packet that waits for the host, or a listen, can be taken back at any time: clear `BK1RDY`, or set `BK0RDY`. The
controller does not begin a transaction with that bank afterwards. One that has begun still ends as if nothing had
happened: with its completion, its count and its move of the toggle.

So a withdrawal is: change the bit, wait 100 µs, then look at the completion once. The longest transaction takes
59.2 µs (USB 5.11.3, worked out for the [Nordic guard](usb-device.md#nordic-guard-on-reconfiguration)). After the
wait the bank belongs to the CPU. `TRCPT` set means that the host took or sent a packet, and the hardware has moved the
toggle. `TRCPT` clear means that it did not, and the toggle has stayed. A bank that the CPU owns already needs no wait.

During the wait the host gets NAK from this bank, and all other endpoints go on. EP0 takes a SETUP too. It waits for the
next pass.

### Arms of EP0

A SETUP withdraws an arm that is in place when it arrives (DS 32.6.2.6). So an arm can meet the wrong request only if the
driver writes it just after a SETUP that it has not seen. That arm does harm only when the host's next token finds it. The
driver takes it back before that. It writes the packet and `PCKSIZE` first, and then, with interrupts masked:

1. look for a SETUP. If there is one, go to step 5;
2. arm: clear `BK0RDY`, or set `BK1RDY` or both `STALLRQ`, or the first two together;
3. wait 1 µs. All changes that one SETUP makes in the registers are closer together than that, so `RXSTP` of a SETUP that
   came before the arm is set by now. One that comes later finds the arm in place, and the controller withdraws it;
4. look again. If there is no SETUP, the arm stands;
5. withdraw all of it: clear `BK1RDY` and both `STALLRQ`, set `BK0RDY`.

**The bound.** If the first look finds no `RXSTP`, the withdrawal is due within 2.4 µs. The host waits for 2 bit times at
least after the handshake of the SETUP (USB 7.1.18.1), and its next token takes 34 more up to its end (USB 7.1.13.2,
8.4.1). That is 3 µs at full speed, and the controller looks at a bank only then. `RXSTP` can come 0.6 µs after the
handshake: `setup_timing` of the self-test measures the time from the first byte of the SETUP in RAM, which includes the
rest of the packet and the handshake. `late_withdrawal` measures the bound itself.

- **It is assembly.** The steps take about 2 µs at 48 MHz in every optimize mode, and the self-test measures the longest arm.
  The same in Zig is fast enough in the release modes, but takes many times longer in a debug build. No other clock has to
  be considered, since USB needs this one.
- **It masks interrupts**, for about 2 µs. A handler that ran between the looks would break the bound. No other driver
  depends on a delay that short: each stands the 6 ms in which the flash erases a row
  ([`samd21-dmac.md`](samd21-dmac.md#timing-budget)).
- **A bus reset has more time**, since the host is silent for 10 ms after it (USB 7.1.7.5). So the driver looks for
  `EORST` after it has unmasked the interrupts, and withdraws the arm then.
- **`PCKSIZE` is written before the first look.** A SETUP that comes around that write can leave its length in
  `BYTE_COUNT`. `RXSTP` is set by the second look, so an arm with that length does not stand.

`CTRLB.GNAK` looks made for this, and is not used. It holds back an answer of EP0 (not those of the data endpoints,
although DS 32.10.1 says so), but a SETUP that arrives while it is set is lost: `RXSTP` stays clear, and the host does not
repeat the request until it has given up waiting for an answer.

### EP0

The hardware gives three guarantees at each SETUP (DS 32.6.2.6):

1. It takes the packet only while `RXSTP` is clear, whatever `BK0RDY` says. So the eight bytes in the buffer do
   not change until the driver clears `RXSTP`.
2. It clears `BK1RDY`, `STALLRQ0` and `STALLRQ1`, and sets `BK0RDY`. An IN packet or a STALL for the old request
   is withdrawn, and OUT answers NAK until the driver listens.
3. It sets both toggles to DATA1.

This is the first of the two edges of [EP0 stale arms](usb-device.md#ep0-stale-arms). The second, an arm written
just after such a SETUP, is what the [sequence above](#arms-of-ep0) closes.

- **SETUP.** Handle an IN completion first (below). Copy the eight bytes, clear `RXSTP` and both completions in
  one write, dispatch. `BYTE_COUNT` is not looked at (below). A request that core refuses gets a STALL, unless a
  newer SETUP has replaced it.
- **IN data and status IN.** Clear `TRCPT1` first, then arm. For a control read, the OUT bank is opened with the
  first IN packet, since the host may end the data stage early. An OUT ends the transfer, and the driver
  withdraws an IN packet that still waits.
- **OUT data.** SETUP and OUT share a buffer, so a new SETUP can overwrite data while the CPU copies it. The
  driver reads `BYTE_COUNT` once, copies at most a buffer's length, waits 15 µs, then looks at `RXSTP` and
  `EORST`. A SETUP that reached the buffer or the count before they were read has set `RXSTP` by then. If either
  is set, the copy is dropped. Only after that is the length compared with the listen, so the 8 of a SETUP is
  never refused as an overrun. Then core gets the packet once.
- **`BYTE_COUNT` of bank 0** has two writers: the controller at every SETUP, whatever `BK0RDY` says, and the
  driver when it arms OUT. A SETUP that lands around the driver's write leaves 8 or 0 there. So:
  - it says nothing about a SETUP. The controller has checked its CRC, and USB 9.3 fixes its length;
  - for OUT data it counts only once the check above has passed;
  - a status OUT ends the read whatever its length, without a look at the count;
  - an arm that took over the 8 is one that the second look withdraws, and each arm writes the word again. The
    other fields never change, so a write that meets a SETUP does not disturb it.
- **SET_ADDRESS.** `TRCPT1` is cleared before the status is armed, and a SETUP does not set it. So `TRCPT1`
  found set proves that the host took the status, even when a new SETUP is pending beside it. The driver calls
  `on_ep0_status_in` before it handles that SETUP, and `set_address` writes `DADD` with `ADDEN`.
- **`ep0_current`** is true while the driver owns the request, the interface is live, and neither `RXSTP` nor
  `EORST` is set.
- **A repeated status or data packet** with the wrong toggle is acknowledged and dropped by the controller (DS
  32.6.2.7).

### Data endpoints

- **`ep_open`** writes the descriptor, then the type in `EPCFG`, then the state in `EPSTATUS`, then the flags and
  their enables. The state is: toggles and STALL clear, `BK1RDY` clear, `BK0RDY` set. The last matters because the
  reset value of `BK0RDY` means "ready to receive".
  - `EPCFG` comes first because the data sheet does not say whether a disabled endpoint keeps a write to
    `EPSTATUS`. The flags, their enables and `STALLRQ` are cleared while it is disabled (DS 32.6.2.2).
  - For a few instructions the endpoint is there with the state it had before. That is harmless: the driver opens
    endpoints only while it serves SET_CONFIGURATION, and the host uses them only after the status stage of that
    request, which is armed later. `ep_close_all` also leaves `BK0RDY` set, but nothing depends on that, since it
    writes to disabled endpoints.
  - A bus reset between the two writes may open the bank again. Nothing can use it: the host has to configure the
    device first, and the next pass begins with the reset.
  - It leaves the opposite direction of the same number alone. The set and clear registers act on the written ones
    only, so neither direction can disturb the other.
- **`ep_close_all`** withdraws every bank, waits once for all of them, sets `EPCFG` of all data endpoints to 0, and
  clears their state and flags. The interrupts go off with the endpoint (DS 32.6.2.2). In the reset branch it does not
  withdraw or wait, since the reset has closed the endpoints already (DS 32.6.2.4).
- **`ep_retire`** withdraws in place. `EORST` is read on entry, after the wait and at the end. If it is set, the call
  returns `Unavailable`.
  - IN: clear `BK1RDY`, wait, drop `TRCPT1`. The endpoint is idle. Whether the host took the packet makes no difference
    to the driver, since the toggle is right in both cases.
  - OUT: set `BK0RDY`, wait, drop a received packet and `TRCPT0`, and keep the replacement length. The toggle stays.
  - STALL is not touched.
- **When a listen opens its bank.** `ep_listen`, `ep_retire` and a clear halt write `PCKSIZE` and clear `BK0RDY` at
  once, except in two cases:
  - Inside the dispatch of a SETUP the endpoint only notes the listen, as `withheld`. `serve_setup` opens all of these
    banks after core has returned. The host sends OUT of a new terminal only after it has seen the status of the request,
    which is armed inside the dispatch. A packet that comes before the bank opens gets NAK and comes again, so none is lost
    and none of before the request is taken.
  - While the endpoint is halted, the listen is `withheld` until the clear.
- **Halt.** The controller tests `STALLRQ` before the bank (DS 32.6.2.7, 32.6.2.9).
  - `.set` on IN writes `STALLRQ1`, and a packet that is armed waits.
  - `.set` on OUT withdraws an armed listen first and keeps it as `withheld`. A packet that came during the wait has its
    ACK, and is reported like any other. Then it writes `STALLRQ0`. The bank must not be open while the endpoint is
    halted. DS 32.6.2.7 says that a data packet that is answered with STALL is discarded, but an open bank stores its
    bytes and its count, without a completion and without a move of the toggle. The packet that comes again after the
    clear would meet a bank that is no longer empty, and the class would get a packet too many or lose one.
  - `.clear` withdraws the bank if the controller still has it, then clears `STALLRQ` and the toggle in one write. The host
    sends this request to an endpoint that is not halted too, so a transaction can be on the bus. After that an IN packet
    that the host did not take is armed again, and a `withheld` listen without a completion opens.
  - `.clear_and_retire_out` also drops a packet that no callback has reported yet, and listens again. A packet that has
    been reported stays for the class to read, as the shared contract asks.
- **A packet longer than the listen** breaks the endpoint's descriptor, and the host has its ACK already. The
  driver drops it and renews the listen, without a callback.
- **A bus reset** clears `EPCFG` of the data endpoints, their flags, their interrupt enables and `STALLRQ` (DS
  32.6.2.4). It does not say what happens to `BKnRDY` and the toggles. The controller clears them too, which
  opens the OUT banks, and `ep_open` writes them always.

### Suspend and remote wakeup

The driver follows [the shared design](usb-device.md#suspend-resume-and-remote-wakeup): one `bus_state`, one
`reconcile` that reports it, and packets as evidence of a resume before they are dispatched. It decides from the
flags, each of which is an event (DS 32.10.7), and not from `FSMSTATUS`. The data sheet does not say how that
register keeps step with them, so a level read beside a flag could contradict it.

| `bus_state` | Enabled | Seen | Then |
| --- | --- | --- | --- |
| `awake` | `SUSPEND` | `SUSPEND` | clear and mask it, clear `SOF` and enable it: `suspended` |
| `awake`, after `wake_at_next_frame` | `SUSPEND`, `SOF` | `SOF` | mask it: the pass was asked for. With `SUSPEND` beside it, the first row |
| `suspended` | `SOF` | `SOF` alone | clear it, mask it, enable `SUSPEND`: `awake` |
| `suspended`, `waking` | `SOF` | `SOF` and `SUSPEND` | the order is unknown: clear both, `suspended`, without a report. On a live bus the next `SOF` comes within 1 ms, alone |
| `waking` | `SOF`, `WAKEUP` | `SOF` alone | as from `suspended`, and mask `WAKEUP` |
| `waking` | `SOF`, `WAKEUP` | `WAKEUP` | clear and mask it, enable `SUSPEND`: the resume signal has begun |
| `waking` | `SOF`, `SUSPEND` | `SUSPEND` alone | clear and mask it: the signal is over and the bus is still silent, so the host ignored it. `suspended`, without a report |

- **Every flag that a pass finds set and enabled is cleared or masked before the pass ends.** That holds for all
  sources: `EORST`, `RXSTP` and `TRCPT` are cleared before their dispatch. If the lifetime ends in a callback,
  `EORST` is still set on purpose, and the next pass starts with it.
- **A suspend is not lost.** A pass clears `SUSPEND` only if it read it as set, and then it ends `suspended`,
  where the next `SOF` decides. One that is set after the read stays set, and is an event once its enable is on.
  This needs less than 3 ms between the read of a flag and its clear, so that no second suspend fits in. They are
  a few instructions apart, and in `.foreground` only another handler can come between them.
- **To clear `SUSPEND` also wakes the pad** from the idle state in which the controller put it (DS Figure 32-7).
  The first row does that once for each suspend. It costs some current, and the bus does not see it.
- **A restart** sets `bus_state` and the enables to those of `awake`, whatever they were, since its `SWRST` has
  cleared the flags and the enables. Core gets no `on_resume`: the new lifetime begins awake.
- **A wrong `suspended` mends itself.** If the bus was awake again before the pass ran, the report is late but
  true, and the next `SOF` follows it with the resume.
- A packet or a bus reset makes the state `awake`, reports it first, and leaves `SUSPEND` as it is. If that is
  set, the pass goes on to the first row. Each `SUSPEND` is used up once, so this cannot repeat without a new
  one.
- **`wake_at_next_frame`** clears `SOF`, which every frame sets, and enables it. It does nothing in the other
  states, or with a revoked lifetime: there is no frame to count on, and the event that ends such a state brings a
  pass anyway. So whoever waits asks again after each pass.
- **`SUSPEND` follows the state of the link, not a time.** It is set once when the link enters suspend. After the
  device's own signal a silent bus is suspended again at once, without another 3 ms, and sets the flag again.
- **`signal_resume`** refuses if `SOF`, `RXSTP` or `EORST` is set. Otherwise it clears `WAKEUP` and `SUSPEND`, enables
  `WAKEUP`, and writes `UPRSM`. The request "can only be sent after INTFLAG.SUSPEND has been set", which `suspended`
  implies; it does not matter that the flag is clear again by then. The signal does not clear an older `SUSPEND`, although
  DS 32.6.2.14 says so, so the driver does. The hardware waits for 5 ms of silence, times the signal itself, within
  the limits of USB 7.1.7.7, and ignores the request if the host's own resume has begun (DS 32.6.2.14). In that case
  the host's `SOF` ends `waking`.

LPM stays off (`LPMHDSK` = 0). The clocks stay on, so an idle device does not meet the suspend current of the
specification by itself. The application lowers the current in `on_suspend`. The driver keeps the chip out of Standby,
which would stop its clock.

The board has no way to see VBUS on a pin. An unplugged cable on battery power looks like suspend, and the next
plug-in like a bus reset.

### Clock, pads and start

USB needs 48 MHz within 0.25 % (DS 32.5.3). `.dfll48m_usb` is the only clock choice of the port that gives it:
the DFLL follows the host's start-of-frame, which DS Table 37-64 calls the best setup for a USB device. The same
table rules out the open loop, so `init` does not compile with another main clock. Before the first frame, and
during suspend, there is no reference and the DFLL runs as if open loop (DS 17.6.7.1.6). It is then off by more than
the limit, and hosts enumerate the device all the same, since it follows from the first frame on. The driver does
nothing about it. `FSTEP` is already the value that the accuracy after a resume depends
on (DS 37.15, note to Table 37-64).

`init`, in this order:

1. `clocks.enable_bus` for AHB and APB, then `clocks.connect(.USB, .GCLK0)`.
2. `CTRLA.SWRST`, bounded wait, then `DETACH` = 1. DS 32.10.1 gives that bit two reset values, 0 in the table
   and 1 in its description. The pull-up stays off either way until `ENABLE`, since the reset has disabled the
   controller (DS 32.8.1).
3. Pull resistors of PA24 and PA25 off, then their USB function. For USB the hardware is said to do that by
   itself (ER 1.13.3), and the driver does not rely on it.
4. `PADCAL` from `calibration.usb_pads()`, which reads the software calibration row (DS 10.3.2) and has the
   vendor's defaults 5, 29 and 3 for a blank one.
5. `QOSCTRL`, `DESCADD`, device mode, `ENABLE`, bounded wait.
6. EP0 with `BK0RDY` set, `bus_state` `awake`, and the enables of the events, which are the same in both dispatch
   modes.
7. Wait until the pull-up has been off for more than 2 ms, then `DETACH` = 0.
8. The USB line in the NVIC, if `dispatch` is `.interrupt`.

If the clocks or a wait of step 2 or 5 fail, `init` returns the error and leaves the device `stopped`.

The wait blocks, in `init` and in the restart below, with `hal.time`, which works in the USB handler too. So no
phase waits for a time that no interrupt would report.

**Restart.** A stop by a fault, such as a write to an armed bank, sets `DETACH`, revokes the lifetime as `detached`, and
leaves the USB line of the NVIC as it is. The pass in which it happens ends with the restart: steps 2 to 7, with
`on_bus_reset` before the pull-up, so that core begins a new lifetime. If the stop comes in a call from outside a
pass, the next pass is the restart. With `.interrupt` the call sets the USB line pending for that, since a detached
controller raises no event. If a bounded wait of the restart runs out, the device ends in `stopped`.

After `stop` and a new `init`, core still has the configuration of the time before. So the first pass that finds
the lifetime `detached` calls `on_bus_reset` before anything else.

`RUNSTDBY` stays 0. A debugger that halts the CPU does not stop the controller (DS 32.5.7), so the host sees
NAK, then its own time-outs.

### Into and out of the bootloader

**In to the image.** The bootloader decides whether to start the application before it touches clocks or USB,
and it leaves its own USB session through a system reset. So an image finds the pull-up off, and the host sees the
drive go away. The peripheral is in its reset state except for `QOSCTRL`, which the bootloader writes before it
starts the image. `init` resets the controller and writes that register too, so nothing that the bootloader left
there matters. The wait in step 7 makes the detach visible also if the start was a debugger's.

**Back to the bootloader.** The host should see its last request succeed, then a clean disconnect:

1. Keep calling `poll` until `FNUM` has moved by 10 frames, the bus suspends or resets, the device has stopped, or
   20 ms have passed. This gets the status stage or the reply out. The loop starts only after the pass that
   delivered the close or the command has returned, since the status of that request is armed at the end of its
   dispatch. In the console the loop runs in the USB handler after `poll`, so it
   needs no event, and the test does not go on meanwhile.
2. `stop()`: disable the USB line, `DETACH` = 1, wait as in step 7 above.
3. `board.reset_to_bootloader()`, or the abort below.

`leave(controller)` does steps 1 and 2.

## Dispatch

`poll` is the only code that consumes events. It runs in one of two contexts:

- **`.foreground`**, as on the other ports. `usb_cdc` uses it.
- **`.interrupt`.** The handler of the USB line runs the same `poll`. It has the lowest priority, 3. The
  handlers of all other drivers and SysTick have priority 0, so USB never delays them, and `hal.time` works
  inside it. The self-test console uses this, because a test keeps the foreground busy and does not call `poll`.
  `usb_self_test` is built for both.

The enabled sources are `EORST`, the suspend flags that `bus_state` calls for, `SOF` after `wake_at_next_frame`, and
`RXSTP` and `TRCPT` of the open endpoints. They are enabled in both modes; only with `.interrupt` is the USB line on.
A bus reset clears the endpoints' enables but not that of `EORST` (DS 32.6.2.4), and the reset branch sets them again.
All are levels, so an event that comes during `poll` enters the handler again.
Foreground code that uses a class or `remote_wakeup` disables the USB line in the NVIC around it, followed by
DSB and ISB. It never waits for USB inside.

### Beside the speaker and the microphone

The drivers of [the speaker and the microphone](samd21-audio.md) share nothing with this one but the main clock. The
controller reads and writes the RAM by itself, and the driver takes no DMA channel, timer, event channel or clock
generator. With `.interrupt` its handler never delays the refill of a half, because of its lower priority. A refill
delays USB by its own length, far below the limits in the [timing budget](#timing-budget). The `load` step of
`usb_self_test` runs the microphone beside USB. No test runs the speaker beside heavy traffic.

A program that uses both has to know:

- **The calls of the audio drivers block.** `start` and `stop` of the output wait for `settle_ms`, `flush` for the
  queue, and `read` of the microphone for up to a half, of which it computes for some milliseconds. With
  `.foreground` nobody calls `poll` meanwhile. A bus reset or a SET_ADDRESS in that time can cost the host a retry,
  and a suspend is reported late. So such a program uses `.interrupt`, or leaves the output running, which is silent
  while nothing is queued, and polls between the calls of `write`.
- **With `.interrupt` the foreground still has a deadline.** It has to fill the output's queue and to call `read` in
  time, and a host that sends without a pause can take most of the CPU. So the program bounds what it accepts from
  the host, and makes the queue long enough for the rest.
- **USB callbacks do not call the audio drivers.** These belong to one context, and the foreground may be inside one of
  their calls. A callback hands its data to the foreground.
- **The sample rates follow the host.** They come from the main clock, which follows start-of-frame. So the pitch moves
  a little when a host appears, by the error that the DFLL had without one.

## The self-test console

### Commands

One line each, answered with one line:

| Command | While a test runs | After its record is written |
| --- | --- | --- |
| `status` | `test=uart step=rate console=windows state=running` | the same with `state=passed` or `state=failed` |
| `abort` | `aborting`, and aborts | `nothing runs` |
| `bootloader` | `aborting`, and aborts | `leaving`, and returns to the bootloader without waiting for the blinks |
| any other line | `commands: status, abort, bootloader` | the same |

A line ends with CR, LF or both, and may be split or joined by packets in any way. An empty one gets no answer. A
close at 1200 baud does what `bootloader` does; the console and `usb_cdc` share its watch.

**An abort is a hang on request.** The handler writes the text `aborted by host` to the crash trace, leaves the
bus as above, and resets through the watchdog as a panic does. The next start therefore stores the step and the
text in the result row, runs what a test does after a crash (`spi_flash_self_test` writes the flash sector
back), and opens the drive. So an abort is as safe at any instruction as a hang is, and no test needs a section
that forbids it.

### When an abort works

| The test | Abort |
| --- | --- |
| waits, computes or loops in the foreground, outside a quiet window | at once |
| is in a [quiet window](#console-modes), masks interrupts for a while, or erases flash | when that ends |
| hangs in the foreground with interrupts on, outside a quiet window | at once |
| hangs in a quiet window, with interrupts masked, in a handler or in a fault | not by the host. The watchdog ends the step after about 16 s and opens the drive |
| hangs before the console starts, or after the host has lost the enumeration and does not try again | as above |

A non-maskable way does not exist: USB cannot raise NMI, and the watchdog covers these cases.

### Share of the CPU

A bulk endpoint has no rate of its own. A host that sends without a pause gets an interrupt for each packet, and the
handler would take most of the CPU from the test. So the console takes input at most once in 20 ms: one line, or one
packet of a longer one. An abort is that late at most, and nobody who reads the answers needs more of them.

In between it does not call the class's `read`. The class then has one packet waiting and does not listen for
another, and the controller answers NAK without an interrupt. Somebody has to call `read` again when the 20 ms are
over, although the bus has no event for that. So the handler asks for a pass at the next start-of-frame with
`wake_at_next_frame`, as long as an interval runs. A silent host costs nothing.

A host that does not read its answers gets no further ones. Its commands still count.

This does not bound control requests, which the driver has to answer, nor bulk packets while the terminal is closed,
which the class drops at once. No serial driver sends either without a pause.

### Console modes

USB can change what a test measures in three ways: the handler takes time from the foreground, the controller's
DMA competes for the RAM, and start-of-frames move the CPU clock. So each test names a mode in `self_test.init`:

| Mode | Meaning | For |
| --- | --- | --- |
| `.live` | the console always runs | tests whose waits have margin for the handler |
| `.windows` | `quiet()` disables the USB line around a timed section, `end()` of the window that it returns enables it. An abort waits for the end of the window. The controller still answers NAK, and still reads its descriptors | cycle counts, masked sections, pulses and captures |
| `.off` | USB is never attached. The host cannot abort; only the watchdog and the end of the test return the board | tests of the clock without a host, and deadlines that even the DMA traffic could break |

The modes:

| Test | Mode | Reason |
| --- | --- | --- |
| startup | `.off` | it checks the clock with no start-of-frame, and resets clock channels and timers |
| DMA, UART, SPI, I2C, ADC, EIC, flash chip, audio output | `.windows` | sections that mask interrupts or count cycles |
| NeoPixel, infrared, microphone | `.windows` | cycle-counted captures of pins, DMA deadlines |
| touch | `.windows` | it compares the lengths of conversions, and looks for flags right after a write |
| watchdog | `.off`, `.live`, then `.off` | it starts the console itself, after it has compared times that start-of-frames would change. The waits after that have margin, and an abort ends them. It detaches before the first reset that it causes, because the host would see each one as an unplugged cable |
| RTC | `.off`, `.live`, then `.off` | as the watchdog's. The host's frames are also the reference for `calibrate` |
| USB | `.off` | it tests the driver itself, and its script has the same ways to end it |

No window is needed around a section that masks interrupts, since the handler cannot run there. Windows do not nest:
an inner one does nothing. `spi_flash_self_test` also has one from an erase to the end of the check after it, so that
an abort comes between two operations of the flash chip.

A test keeps its mode only if its checks pass both without a host and with the host script asking for `status`
without a pause. If they do not, it moves one row down in the table of modes. The README of the examples and the
answer to `status` name the mode, so the host knows beforehand whether an abort can work. With a clock other
than `.dfll48m_usb` the console is compiled out, and every test is `.off`.

While the host enumerates the device, a window over 2 ms can cost it the first request after SET_ADDRESS, and
one over 10 ms the first after a reset ([timing budget](#timing-budget)). Either costs a retry of the
enumeration, not the test. A host waits some seconds for the answer to a lost request, so a short test can be over
before the console can be used. If such a test hangs after a lost enumeration, the host may have no port and so no
way to abort it. Then the watchdog ends it.

A test never waits for the host. The console starts after `hal.init`, and the test runs and returns to the
bootloader the same way with nothing connected.

## Design tables

### Phases

| Phase | Hardware | Entered by | Left by | Event that leaves it | Owner of the transition |
| --- | --- | --- | --- | --- | --- |
| `off` | disabled or in reset | reset | `init`, which returns attached or `stopped` | the call | foreground |
| `live` | attached | `init`, the restart, the reset branch | `EORST` seen by a submission or `ep_retire`; a stop; `stop()` | n/a | whoever makes the call: dispatch context, or foreground with the USB line disabled |
| `revoked` | attached, `EORST` latched, lifetime `unavailable` | `ep_retire`, a refused submission | reset branch of the next pass | `EORST`, still set | dispatch context |
| `detached` | `DETACH` = 1, lifetime `detached` | a stop by a fault | the restart, or its time-out to `stopped` | the end of the same pass, or the pending USB line | dispatch context |
| `stopped` | `DETACH` = 1, USB line off | `stop()`, `init` or a restart that failed | system reset, or `init` | the call | foreground |

In the code `revoked` is the phase `live` with a revoked lifetime.

EP0 has the phases of [EP0 stale arms](usb-device.md#ep0-stale-arm-phases), `bus_state` those of [the suspend
design](usb-device.md#suspend-phases), with the events [above](#suspend-and-remote-wakeup). A data endpoint is
`closed`, `idle`, `armed`, or `held` (OUT only: a packet waits for `ep_listen`). An OUT endpoint that is `armed` can be
`withheld`: the class listens and the bank is closed, until the SETUP dispatch returns or the halt is cleared,
whichever is later.

### Ownership

| State | Written by | Read by | Guard |
| --- | --- | --- | --- |
| EP0 SETUP bytes | controller while `RXSTP` is clear | `poll` while it is set | `RXSTP` |
| EP0 OUT data | controller | `poll`, into its own copy | 15 µs and `RXSTP` after the copy |
| IN buffer, `PCKSIZE` of bank 1 | dispatch context or class caller while `BK1RDY` is clear | controller while it is set | `BK1RDY`, and after a withdrawal the guard |
| data OUT buffer, `PCKSIZE` of bank 0 | controller while `BK0RDY` is clear | class caller while it is set | `BK0RDY`, and after a withdrawal the guard |
| EP0 `BYTE_COUNT` of bank 0 | controller at every SETUP and accepted OUT; the driver at each OUT arm | `poll`, for OUT data only | none for a SETUP, so it is not used there; `RXSTP` 15 µs after the copy for data |
| EP0's arm in `EPSTATUS` | the driver, and the controller at a SETUP | controller | interrupts masked, and `RXSTP` 1 µs after the arm |
| `withheld`, `halted` of an OUT endpoint, and whether a SETUP is being dispatched | `serve_setup`, the calls that listen, `ep_set_stall`; `ep_close_all`, a reset and a restart clear them | the same | one context at a time |
| `EPSTATUS` | hardware, and all contexts through set and clear registers | all | one write per change |
| `CTRLB` | `init`, `poll`, `stop`, `signal_resume` | hardware | one context at a time |
| `EPINTFLAG`, `INTFLAG` | hardware sets, `poll` and the owner of a withdrawal clear | all | one bit per event |
| `bus_state` | `reconcile`, `signal_resume` | the same | one context at a time |
| request and arm of EP0 | `poll` and the calls core makes from it | `ep0_current` | dispatch context |
| console: line, answer, time of the last input | USB handler | USB handler | none needed |
| console: name, mode | foreground, before the USB line is enabled | USB handler, for `status` | the USB line |
| console: step, state | foreground | USB handler | single words. A step is a pointer to its name |
| crash trace, for an abort | USB handler | the next start | the handler does not return to the foreground |

### Events × phases

`off` and `stopped` have no events: the interrupt is off and nobody polls. In `detached` the bus can raise none,
and flags that are left over go with the `SWRST` of the restart.

| Event | `live` | `revoked` | Cleared |
| --- | --- | --- | --- |
| `EORST` | drop SETUP and all completions by the driver's own clears, withdraw EP0's arms, address 0, EP0 set up again with its interrupts, `reconcile(awake)`, `on_bus_reset` | the same, first thing in the pass, and the lifetime is `live` again | before the flags of EP0 and before the callback, so a later one stays |
| `RXSTP` | commit a proven status IN, dispatch, then open the banks that were `withheld` meanwhile | dropped with the reset | after the copy |
| `RXSTP` during a callback, a guard or an arm | `ep0_current` is false; the arm is withdrawn, by the controller or before the host's next token; the next pass dispatches | the same | next pass |
| `EORST` during a SETUP dispatch or a guard | the call that sees it revokes the lifetime. A bank that is `withheld` opens after the dispatch all the same, which has no effect: the reset has closed the endpoint. The reset branch forgets what was `withheld` | n/a | next pass |
| data packet of the host inside a guard | it ends as usual, and its completion counts once: dropped by a retirement and by `.clear_and_retire_out`, kept by the other halt actions | n/a | by whoever withdrew the bank, or by `poll` |
| data packet of the host for a closed bank | NAK, and STALL while halted. The host sends it again | the same | n/a |
| EP0 `TRCPT1` | next packet, or commit the address and end the request | dropped | before the callback, and before each arm |
| EP0 `TRCPT0` | data: checked copy, `on_buffer`. Status: end the request | dropped | before the bank is armed again |
| data `TRCPT1` | `idle`, `on_buffer`. The flag is read after the callback for `TRCPT0`, which may have withdrawn the packet | dropped | before the callback |
| data `TRCPT0` | `held`, `on_buffer`, also while halted; a packet longer than the listen is dropped and the listen renewed | dropped | before the callback; the bank stays closed until `ep_listen` |
| `SUSPEND`, `SOF`, `WAKEUP` | the table [above](#suspend-and-remote-wakeup), after the packets | after the reset branch | cleared or masked in the same pass |
| `RAMACER`, not enabled | counted in `late_accesses`. The host sees a bad packet and asks again | the same | `poll` |
| clock loses start-of-frame | nothing: the DFLL holds, and follows again by itself | the same | n/a |

If `EORST` and `RXSTP` are latched together, the SETUP is dropped, as [on every
port](usb-device.md#enforcement-in-the-ports): `EORST` comes at the end of the reset (DS 32.6.2.4) and the host
sends nothing for 10 ms after it (USB 7.1.7.5), so in a pass within that time the SETUP is one from before the
reset, which the reset has ended.

Console:

| Event | Test runs | Test done | Leaving |
| --- | --- | --- | --- |
| `abort` | to leaving, then reset through the watchdog | refused | ignored |
| `bootloader`, 1200-baud close | as `abort` | to leaving, then `reset_to_bootloader` | ignored |
| other line, or one that is too long | one line of help | the same | ignored |
| input within 20 ms of the last | waits, and is refused by the controller once a packet waits | the same | ignored |
| test calls `finish` | record, blinks, then leaving | n/a | the reset wins |
| bus reset, suspend or terminal closes | drops a partial line and an answer that was not taken | the same | ends the wait |

### Entry points × phases

| Call | `off` | `live` | `revoked` | `detached` | `stopped` |
| --- | --- | --- | --- | --- | --- |
| `init` | runs, and blocks for the wait | not allowed | not allowed | not allowed | runs |
| `poll`, `interrupt` | not allowed | runs | reset branch first | restart, which blocks for the wait | returns |
| `wake_at_next_frame`, after a pass | returns | enables `SOF`, if the bus is awake | returns | returns | returns |
| `leave`, after a pass | not allowed | polls for some frames, then `stop` | ends with the reset, then `stop` | `stop` | returns |
| `ep_writev`, `ep_readv`, `ep_listen` | not allowed | run. A latched `EORST` revokes. A write to an armed bank is a fault and stops the device | return 0 or nothing | return 0 or nothing | return 0 or nothing |
| `ep_open`, `ep_close_all`, `ep_retire` | not allowed | run, from `poll` only. The last two block for the guard | `Unavailable`; others return | `Detached`; others return | as `detached` |
| `ep_set_stall`, `signal_resume` | not allowed | run. `ep_set_stall` blocks for the guard if the controller has the bank, except for `.set` on IN | `Unavailable`, `NotSuspended` | as `revoked` | as `revoked` |
| `set_address` | not allowed | from `on_ep0_status_in` | returns | returns | returns |
| `stop`, not from a callback | returns | runs | runs | runs | returns |

All calls but `init` and `interrupt` come from the dispatch context, or from the foreground with the USB line
disabled.

### Timing budget

| Quantity | Value | Source | Used in |
| --- | --- | --- | --- |
| Pull-up off | more than 2 ms | the shared minimum ([controlled detach](usb-device.md#controlled-detach-when-in-place-retirement-does-not-qualify)); USB 7.1.7.3 | `init`, the restart, `stop`; each blocks |
| Settle time of an EP0 arm | 1 µs | longer than the changes of one SETUP are apart, which `setup_timing` of the self-test measures | between the arm and the second look |
| First look for a SETUP to the withdrawal | under 2.4 µs | 36 bit times from the handshake to the end of the next token (USB 7.1.18.1, 7.1.13.2, 8.4.1), less the delay of `RXSTP`; `late_withdrawal` measures it | every arm of EP0 |
| Interrupts masked | about 2 µs for each arm of EP0 | the row above | other drivers, which stand 6 ms |
| Check after an EP0 OUT copy | 15 µs | from the first data byte in RAM to `RXSTP` takes at most the rest of a DATA0 packet of 8 bytes and the handshake: under 120 bit times with bit stuffing (USB 7.1.9, 8.4), 10 µs. `setup_timing` measures less | control writes |
| Transaction in flight | 59.2 µs, guard 100 µs | USB 5.11.3 | each withdrawal: `ep_close_all` once, `ep_retire` and a halt once for each endpoint that the controller has. So a change of the terminal blocks for up to 200 µs |
| `poll` gap across a bus reset | under 10 ms | reset recovery, USB 9.2.6.2; `EORST` at the end of the reset | both dispatch modes |
| `poll` gap after SET_ADDRESS | under 2 ms | USB 9.2.6.3 | both dispatch modes; a miss costs an enumeration retry |
| Report of a suspend | within 7 ms of `SUSPEND` | 10 ms less 3 ms, USB 7.1.7.6 | `on_suspend` |
| Pass after `SOF` while suspended | no bound | a late pass can find `SUSPEND` beside it, and then reports the resume a frame later | `suspended`, `waking` |
| Handler held off by flash | up to 6 ms per row erase | DS Table 37-45 | within the reset gap, but not within the one after SET_ADDRESS |
| Idle time before a remote wakeup | 5 ms | done by hardware, DS 32.6.2.14 | `signal_resume` |
| Input of the console | one line or 64 bytes in 20 ms | choice: [share of the CPU](#share-of-the-cpu) | `console_commands.zig` |
| Service before leaving | 10 frames, at most 20 ms | choice: the reply and the status stage need a few frames | `leave` |
| `SWRST`, `ENABLE` | at most 10 ms each | choice, no figure in DS 32.8.1, 32.8.2; `init` returns `Timeout` | `init`, the restart |

### Spec rules

| Clause | Rule | Host test |
| --- | --- | --- |
| USB 8.4.6.4, 8.5.3 | every SETUP is taken and ends the old request | a SETUP at each step of each EP0 arm |
| USB 8.5.3 | no status or data of an old request reaches a new one | the model hands out no packet that was armed for another SETUP |
| USB 9.4.6 | the new address counts from the end of the status stage | status and next SETUP latched together; SETUP without status |
| USB 7.1.7.5, 9.1.1.3 | a reset gives address 0 and no configuration | reset at each step; SETUP latched with it and after it |
| USB 8.6, 9.4.5 | toggles survive a retirement, and start at DATA0 after clear halt and configuration | both toggles × host took it, did not, or takes it during the guard |
| USB 5.8.4, 8.4.5 | a packet that got STALL comes again after the clear, and the class gets it once | a halt of each direction under traffic, with every way in which an open bank could react to a stalled packet |
| USB 5.8.3 | a full last packet is followed by a zero-length one | written by core; the model sees it once |
| USB 7.1.7.7, 9.4.9 | remote wakeup only when suspended and allowed | `signal_resume` in each `bus_state` |
| DS 32.6.2.6, 32.6.2.7 | nothing is written past a buffer | the model writes CRC bytes as described; guard bytes stay |
| ER 1.5.1 | bus clock first | order of calls in `init` |

### Errata

| Item | Revisions | Handling |
| --- | --- | --- |
| 1.2.1 DFLL writes before it is requested | all | in `clocks` already |
| 1.2.2 false out-of-bounds interrupt of the DFLL | all | its interrupts are not used |
| 1.2.3 DFLL status wrong in USB recovery mode after a suspend | all | status never read |
| 1.5.1 register read without the bus clock | all | order of the clocks |
| 1.5.7, 1.5.8 standby; 1.14.2 wake from idle 1 and 2, standby | all; A to C | no sleep in this driver, and no standby while it is attached |
| 1.13.1, 1.13.4 PA24 and PA25 as GPIO | A to D; A to E | not used as GPIO |
| 1.13.3 pulls stay on under an alternate function, "with the exception for USB" | all | switched off anyway |
| 1.18.1 frame length correction | A | host mode only |

There is no item about the USB controller in device mode.

## Prior art

- **TinyUSB** `src/portable/microchip/samd/dcd_samd.c` (MIT, newest on its main branch). Taken over: descriptor
  layout, single banks, service levels 3 and 3, SETUP copied before `RXSTP` is cleared and with no look at
  `BYTE_COUNT`, `SUSPEND` cleared on entry and its counterpart enabled in turn. Different: it runs multi-packet
  transfers, since its classes hand over whole transfers. It drops an armed IN packet when it halts the
  endpoint, because `BK1RDY` survives the STALL; the shared contract wants the packet kept. It ignores suspends
  until the host has set an address; here the application sees them, as the shared document allows. It takes
  `WAKEUP` as the resume, which the device's own signal sets too; here `SOF` decides. It keeps SETUP in a buffer
  of its own by moving `ADDR` after each packet; this design shares the buffer and checks after the copy, which
  leaves no moment at which `ADDR` is wrong. It publishes EP0 arms with no check for a newer SETUP, and its
  "close all endpoints" is empty.
- **Zephyr** `drivers/usb/udc/udc_sam0.c` (Apache-2.0, newest on its main branch). Taken over: one EP0 buffer
  for SETUP and OUT, calibration defaults, EP0 set up again at `EORST`, and the reliance on the hardware to
  cancel EP0 transfers at a SETUP. It clears `RXSTP` before it copies the eight bytes, which lets the next SETUP
  overwrite them; here the copy comes first. It logs a SETUP whose `BYTE_COUNT` is not 8 and takes it all the
  same. It reports a resume at `EORSM`; here `SOF` does, which also covers a host that resumes without the
  signal. Its dequeue clears `BK1RDY` with interrupts locked. That does not wait for a packet on the wire; the
  withdrawal here does. It splits work between a handler and a thread; here one context does all of it.
- **Adafruit `uf2-samdx1`** (MIT): polled, with the same pad defaults and the same DFLL mode on this board. Its
  start code gives the facts of [Into and out of the bootloader](#into-and-out-of-the-bootloader).
- **Adafruit ArduinoCore-samd** (LGPL, read for behavior only): serves USB from an interrupt, so a sketch that
  never returns can still be replaced through the 1200-baud close. The console takes over that idea. Its handler
  has the highest priority; here it has the lowest, so that tests of other drivers stay valid.
- **`port/nordic/nrf5x/src/hal/usbd.zig`:** publication under a check, the withdrawal with a guard of 100 µs and one
  look at the completion, one guard for all endpoints of a configuration, `bus_state` with one reconcile. Its EP0 can
  only contain the race after the write. This controller lets an arm be taken back up to the host's next token, which
  closes it. It publishes the empty listen inside the retirement, so a packet can enter it during the dispatch; here
  the bank stays closed until then.
- **`port/raspberrypi/rp2xxx/src/hal/usb.zig`:** the retirement of RP2350: ask for ownership, wait, account for
  the packet once. It keeps an empty listen armed during the dispatch, since its controller cannot take an OUT buffer
  back safely, and after the dispatch it drops a packet that has arrived there. The point in time is the same here, the
  end of the dispatch, but this controller can keep the bank closed. So the host gets NAK instead of an ACK for a packet
  that is dropped.
- **`port/wch/ch32v/src/hals/usbfs.zig`:** one small state machine over registers with a host model. Its
  controlled detach is what this driver does after a fault.
- **`port/stmicro/stm32`, STM32F103:** serves USB from an interrupt with the rule that foreground calls are
  serialized with it. That stack is separate from core; here the rule applies to core's controller.
- **`examples/nordic/nrf5x/src/circuit_playground_bluefruit`:** the console's shape, and the watch for the
  1200-baud close, which is shared from now on.

No driver among these uses `GNAK`.

## Shared patterns

- [USB device stack](usb-device.md): `DeviceInterface`, EP0 rules, terminal sessions, the [close
  record](usb-device.md#close-record), suspend. Its `poll` may run in an interrupt handler, as described there.
- [Interrupt handling](interrupts.md): the vector is given to the image through `microzig_options.interrupts`.
- [SAMD21 startup, clocks and time base](samd21.md): clock choices, calibration, `hal.time`.

## Evidence

The data sheet does not state everything that this driver relies on, and is wrong in some places. The
[self-test](#the-self-test) checks these on a board: how close together the changes of one SETUP come,
how long an [arm of EP0](#arms-of-ep0) can be taken back, the check after an EP0 OUT copy, the clock without frames and with them, what a bus reset clears,
and the suspend flags and the resume signal. Apart from a board there are:

- **Host tests** of `Device(IO, config)` on a model of the controller that is written from DS 32.6.2.4 to
  32.6.2.14, and from the self-test where the controller differs: a SETUP, a reset and a host packet injected before and
  after every register access of `poll`, of each arm, and of `ep_retire`, `ep_close_all` and each halt action. Both
  dispatch modes run core's controller with the CDC class through an enumeration, echoes and terminal sessions.
  `zig build test` in the port runs them. These rules are checked:
  - No request is lost, whenever its SETUP comes. The model loses one that meets `GNAK`.
  - The host's token finds no arm that is older than the last SETUP. It comes no sooner than USB allows, and interrupts
    that wait for the end of a masked section run right after it.
  - No bank is written or armed again within the guard after its withdrawal.
  - No OUT bank of a data endpoint is open during a SETUP dispatch after a retirement, nor while its endpoint is halted.
  - For each flag, and each pair of flags latched together, in each `bus_state` and lifetime: the handler
    returns, and the model does not enter it again without a new event.
  - A suspend, a resume and an ignored wakeup injected before and after every access of `reconcile` end in the
    state of the bus once the model has sent one more frame or 3 ms of silence.
  - After a stop at every point that has one, in both modes and from the foreground, the device attaches again
    with no call but the handler or `poll`, no sooner than 2 ms later.
  - A SETUP before and after every access to `PCKSIZE` of EP0 is dispatched, and its bytes and length reach
    neither OUT data nor a refusal.
- **An emulator run** of the linked `usb_cdc` from its vector table, by hand, on an emulated Cortex-M0+ with a
  second model of the controller and a scripted host: enumeration in the order of Windows, echo of all lengths
  around one and two packets, a terminal that closes and opens again, and the 1200-baud close up to the reset with
  the bootloader's flag set. It shows that the image starts, that register addresses and packing are as the data
  sheet has them, and that `poll` stays far within its bounds. SETUPs that come around each arm show the same for the time
  from the first look to the withdrawal, in every optimize mode.
- **An emulator run** of both images of the self-test on that emulator, by hand. The host script itself runs there,
  on a scripted bus. Every step passes. Then the model behaves differently in one respect at a time, and the check for
  it fails. It also covers a host that never comes, a host without the script, a script that falls silent, a hang and a
  panic. This proves the test, not the chip.
- **Host tests of the console's table**: lines split and joined in every way, unknown and overlong ones, each command
  while a test runs and after it, the 1200-baud close, the bound on input, commands that wait for the end of a quiet
  window, new sessions, and a host that does not read. The port's `zig build test` runs them.
- **An emulator run** of every self-test with a console, by hand, with `self_test_console.py` on the scripted bus:
  without a host, with a host that asks for `status` without a pause, and with aborts, `bootloader` and 1200-baud
  closes at swept times, in quiet windows too. The checks pass as without a host, an aborted test leaves its step and
  `aborted by host` in the result row, and the bootloader follows. The emulator does not count wait states of the
  flash or accesses that the controller's DMA delays. So it cannot judge the checks that depend on single cycles:
  the captures of the NeoPixels and of the infrared carrier, the DMA deadlines of the microphone, and the comparison of
  conversion times in the touch test.
- **Tests of the logic of both scripts**, beside them.

On a board, both images of the self-test pass. The same goes for the self-tests with their console, with a script that asks for
`status` without a pause and without one, and for the echo and the 1200-baud close of `usb_cdc`.

### The self-test

`usb_self_test` measures the controller and checks the driver, together with its host script. No step needs a hand on the
board. The image goes back to the bootloader by itself if no host appears or the script falls silent, and the watchdog
covers a hang. The [README](../../examples/microchip/samd21/README.md#usb-self-test) has the steps, the checks, the limits
and the record. Two images hold the same test, one for each dispatch mode. In both, the steps that time single
events poll from the foreground, with the USB line disabled.

- **Two functions, one after the other.** The first has a vendor interface with the descriptors of Microsoft OS
  2.0, so that Windows uses WinUSB and a script without any rights can send control transfers with short time-outs
  and abandon them. The driver of a serial port cannot. The second function is a serial port, for the terminal
  sessions. The device changes over with a controlled detach.
- **The order** puts the steps first that the driver depends on most, and the changeover last. The script reads the
  record and the device's list of errors after every step.
- **A late withdrawal of EP0's status** is served by hand, without the driver. The status is armed as soon as `RXSTP` is
  set, and taken back after a time that is swept from nothing to well beyond the bound. The requests have no data stage,
  so the host's next token is the one that asks for the status. The record has the longest time after which none had
  gone out, and the shortest after which one had. The test passes if none went out within the 2.4 µs that the driver may
  need. It runs once with `RXSTP` cleared before the arm, and once with it left set, as a driver leaves it that has not
  seen the SETUP. The driver's own longest arm is measured over the whole test, and has to stay below the bound.
- **Withdrawal** runs twice at swept times: once through the driver, and once by hand, which tells a fault of the driver
  from one of the controller.
- **A halted OUT endpoint** gets traffic through the driver. Then two probes without the driver send one packet each to a
  halted endpoint, with the bank closed and with it open, and record completion, toggle, byte count and buffer. The one with
  the open bank has no pass or fail, since the driver never leaves a bank open there.
- **Port resets** come only from a script on Linux. WinUSB offers none, and the calls to the hub need an
  administrator. On Windows the device leaves the bus and comes back, which ends in the same enumeration with its
  two bus resets.
- **Attach without a host** is an attach of less than the 100 ms for which every host waits (USB 7.1.7.3). The
  device sends its own resume signal in that time.
- **After an abandoned request** the next SETUP can meet a set `RXSTP` for as long as the firmware is late, and then
  gets no answer. The device never sees such a request, so only the host can tell. WinUSB reports a request without data
  that ends this way as a success, after the whole time-out. So the script goes by the time that the request took,
  repeats one that failed for longer than the firmware's longest pause, and counts only a refusal, wrong data, or a
  request that the device has seen and that failed all the same.
- **Load.** An overflow of a timer triggers each beat of the memory transfer, every few cycles. A trigger that is a
  peripheral's empty data register would give one beat only, since nothing is written to it (DS 27.6.4.1).
- **Load in the interrupt image.** A host that always has a packet keeps the handler so busy that the foreground
  cannot compute the microphone's samples in time. That says nothing about the controller's DMA, so the test keeps the USB
  line disabled for half of the time while the foreground computes. A program with `.interrupt` and a deadline in
  the foreground has to bound its traffic as well, as the [console](#share-of-the-cpu) does.
- **Terminal sessions.** A program may raise DTR when it opens a port, and drop what has arrived by then, as pyserial does.
  Then the start of the stream is missing at the host, and nobody has lost it on the bus. So in every other session the
  script raises DTR only after the port is open and empty, and requires the whole stream. In the others it accepts a missing
  start, but no gap after it.
- **Beyond that**: echo of all lengths around the packet size, zero-length packets included; control
  requests abandoned at random times, each followed at once by another; halt set and cleared in both directions
  with traffic; terminal closes during traffic in both directions, with numbered frames, one of them at 1200 baud.

`abort`, `bootloader` and the 1200-baud close as a request to leave are not steps of this test, because each ends the
run. `self_test_console.py` checks them with the images of the other tests: it sends one during a busy loop, during
masked sections or after the test, and waits until the device has left the bus. Every test leaves the bus by itself in
the end, so that proves nothing. The script accepts two proofs: the record of the abort in the drive of the bootloader,
or a device that is gone sooner after its last `state=running` than the blinks can end. Their length depends on the
result, which is why `status` tells it. Without a proof the script says so, and does not pass. The
[README](../../examples/microchip/samd21/README.md#self-test-console) has the commands.
