# nRF5x bench console

These instructions cover both BLE gate variants, the OpenThread CC310 KAT,
and the CC310 self-tests that use the DTR-aware terminal harness, including
raw-record capture.

Open the CDC terminal and wait for the console prompt or the start of its
report. Send commands as plain lines terminated by CR or LF. This also
applies to BLE role commands, bootloader commands and raw-record
acknowledgments. An image reads input only while the terminal holds DTR set: a
line sent with DTR clear, `uf2` included, is not answered then, and it is read
once a terminal sets DTR.

If the KAT finds other data in its QSPI settings region, it shows an erase
prompt on each terminal open until it receives `erase`, and answers `Done` on
the terminal that sent it before the KAT's lines. Once the settings
region is ready and the KAT has run, the open terminal, the one that sent
`erase` included, and each terminal opened later get the KAT report after a
`SELFTEST cc310_kat REPORT bytes=<n> crc32=<hex>` line. Keep the first copy
whose length and CRC-32 (as zlib.crc32) match.

`xiao_nrf52840_sense_cc310_settings_foreign` makes that prompt appear without
a probe, and without erasing another application's data. It looks at the Thread
settings region as a Thread image does at start. If the region holds the
settings tag or is blank, it writes data that is not the tag at the region's
start, erasing the tag's sector first if the tag is there, and reports
`marker_written`. If the region already holds other data, the prompt shows
anyway: it erases and writes nothing and reports `region_left_alone`, naming
what it found. Either way `region_not_claimed` must pass. It prints
`SELFTEST cc310_settings_foreign` lines and serves `uf2`. The next Thread image
to start, the KAT included, then waits for `erase`, which erases the region and
claims it again.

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
