# nRF5x bench console

These instructions cover both BLE gate variants, the OpenThread CC310 KAT,
and the CC310 self-tests that use the DTR-aware terminal harness, including
raw-record capture.

Open the CDC terminal and wait for the console prompt or the start of its
report. Send commands as plain lines terminated by CR or LF. This also
applies to BLE role commands, bootloader commands and raw-record
acknowledgments.

If the KAT finds other data in its QSPI settings region, it shows an erase
prompt on each terminal open until it receives `erase`. Once the settings
region is ready and the KAT runs, a reopened terminal gets the KAT report.

Keep the terminal open while a command is unanswered or a report is in
progress. The current CDC driver can retain stale USB data across a terminal
reopen. A DTR edge resets the application's line parser and report replay
position. CDC receive data stays queued in the driver.

## BLE gate USB activity

The BLE gate measures CPU service delay. It waits for CDC bulk IN to become
idle before each trial, keeps the USBD interrupt masked, and skips USB polling
while the trial is active. It samples the latched USBD events at the measured
window boundaries without clearing them. A trial that ends without an accepted
Disconnection Complete, such as a cleanup Disconnect that timed out, takes its
end sample when the trial ends. EP0 setup or data, bulk or interrupt
data, and a bus reset void the trial and use a replacement from the shared
retry budget. The report gives the total and USB-specific void counts.

An EP0 status stage armed before the window may finish in hardware without a
new event. The USBD interrupt remains masked and the window never polls USB,
so this status stage runs no firmware in the measured window. See the
[nRF52840 Product Specification v1.11, §6.35.9, figures 205 and 207](https://mm.digikey.com/Volume0/opasdata/d220001/medias/docus/6469/NRF52840-DK.pdf#page=858).
