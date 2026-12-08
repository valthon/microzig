# MicroZig IEEE 802.15.4 sniffer

Capture 2.4 GHz IEEE 802.15.4 traffic from a board running the
[MicroZig sniffer firmware](../../docs/design/ieee802154-sniffer.md).
The host tool needs Python 3.9 or later and pyserial. The firmware appears as
a USB serial device with VID:PID `1209:0001` and serial number `MZ154`.

## Install for Wireshark

Find the personal extcap directory in **About Wireshark → Folders**. Create
that directory if needed. Use the directory Wireshark shows for your
installation, including any `wireshark` subdirectory shown there.

- **Linux.** Install your distribution's Python 3 and pyserial packages
  (on Debian and Ubuntu, `python3` and `python3-serial`). For a Python
  installation managed separately, use `python3 -m pip install pyserial`.
  Copy `microzig_802154.py` to the personal extcap directory and run
  `chmod +x microzig_802154.py` there. Your user needs read and write access
  to the serial device. On distributions that use the `dialout` group, add
  your user to it and sign back in.
- **macOS.** Install Python 3 and run `python3 -m pip install pyserial` with
  the interpreter that will run the script. With a Python installation that
  requires a virtual environment, install pyserial inside that environment.
  Copy `microzig_802154.py` to the personal extcap directory and run
  `chmod +x microzig_802154.py` there. If Wireshark launched from Finder uses
  a different interpreter, set the first line of the installed script to
  `#!` followed immediately by the absolute path to that environment's
  `python3` or to the interpreter where you installed pyserial.
- **Windows.** Install Python 3 with the `py` launcher and run
  `py -3 -m pip install pyserial`. Copy `microzig_802154.bat` and
  `microzig_802154.py` together to the personal extcap directory. The
  batch launcher uses the same `py -3` interpreter. The sniffer needs no
  capture driver. Without Npcap, Wireshark covers its interface list with a
  message saying so. Click **Don't show this message again** to see the list.

Plug in the board and restart Wireshark. If the interface list shows an
installation hint for pyserial, install it into the Python that Wireshark
uses to launch the script. Close other programs that have the serial port open.

## Capture in Wireshark

1. Open the options for **MicroZig IEEE 802.15.4** on the capture screen.
2. Enter a channel or a list such as `11,15,20-22`. Channels are 11–26, and the
   default is channel 15. The dwell time is in milliseconds and defaults to
   100 ms, with a minimum of 10 ms. A list with more than one channel hops in
   the order given.
3. Enable **Include bad FCS** to see corrupt frames with their original FCS
   bytes. Leave it off to capture only good-FCS frames.
4. Start capture. Type a new channel list into the interface toolbar's
   **Channels** field and press Enter to retune within the same capture.
   The dwell setting carries over to the new list. Until Wireshark closes,
   later captures use the toolbar's channels instead of the ones in the
   options. Clear the field and press Enter to return to the options' channels,
   or use **Reset** between captures, which also clears the log. The
   **Sniffer log** and the status bar report losses and device errors. Stop
   with Wireshark's normal Stop button.

Use Wireshark display filters to narrow the view. This source does not
implement capture filters. The firmware currently uses the same USB serial
number on every board, so Windows can conflate identical boards. Use the
port shown in the interface name to identify devices that enumerate separately.

## Capture without Wireshark

Install Python and pyserial as above. From this directory on Linux or macOS:

```sh
python3 microzig_802154.py --output capture.pcapng --channels 11,15,20-22 --dwell 100
```

On Windows:

```bat
py -3 microzig_802154.py --output capture.pcapng --port COM3 --channels 15 --bad-fcs
```

When exactly one matching board is attached, omit `--port` to select it
automatically. With several boards, pass the device explicitly, for example
`--port /dev/ttyACM0` on Linux or a `/dev/cu.usbmodem…` device on macOS.
Use `python3 -m serial.tools.list_ports -v` (`py -3 -m serial.tools.list_ports
-v` on Windows) to look up ports. The output path must be new. Press Ctrl+C
to stop and open the resulting pcapng file later. Reports go to standard
error. The pcapng holds everything the board sent, with per-packet loss
metadata and a statistics block each second. The final one has the totals. A rejected stop or missing acknowledgment is an error.

The script waits up to five seconds for command replies and treats five
seconds without device statistics as a stalled capture, even on a quiet
channel. If the device disconnects, reconnect it and start a new capture.

[Wireshark extcap developer guide](https://www.wireshark.org/docs/wsdg_html_chunked/ChCaptureExtcap.html)
