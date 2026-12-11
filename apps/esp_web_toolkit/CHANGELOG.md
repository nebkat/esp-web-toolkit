# Changelog

Each version is published at `https://nebkat.github.io/esp-web-toolkit/vX.Y.Z/`.

## 0.8.0-beta.1 — 2026-12-11 (beta)

- Experimental: the partition table is read where the bootloader records it, in the `partition_table_offset` field proposed in [espressif/esp-idf#19102](https://github.com/espressif/esp-idf/pull/19102), not yet in ESP-IDF; stock bootloaders record nothing, and the table is then found as in 0.7.0. This covers the connected device, flash images and bundles on the Inspect page, and a bundle's or plan's own bootloader. A bootloader that moves the table always gets its table written where it looks, a flash that has no table to put there is refused, and so is a bundle whose manifest puts the table somewhere its bootloader doesn't record.

## 0.7.0 — 2026-12-11

- The partition table is read where one is found in the first 128 KiB of flash, so a device or flash image built with a moved table (`CONFIG_PARTITION_TABLE_OFFSET`) is read where it is rather than at 0x8000. A copy of a table kept inside its own layout isn't taken for it. A table written to a device without one still goes at 0x8000.
- A bundle's `manifest.json` says where its table goes with `partition_table_offset` (`"0x10000"`). A table that moves is written even where its layout matches, and the old one is erased once the bootloader is in, so it isn't found first.
- A bundle manifest's `tableMatch` is `partition_table_match`, to match. `tableMatch` is no longer read.

## 0.6.5 — 2026-10-23

- Flash page: the planned operations tick off as they flash, with a Stop button while it runs, and the plan is kept afterwards to flash the next device the same way. The second confirmation is gone.
- One-click flasher: a Stop button while flashing.
- A partition table that reaches past the connected device's flash is refused before anything is written, on both the Flash page and the one-click flasher.

## 0.6.4 — 2026-10-14

- One-click flasher: `&remote=<ws url>` on a bundle link flashes a device shared through a relay, with no Web Serial needed on this end; the copied link keeps it.

## 0.6.3 — 2026-10-13

- Leaving a page stops the reads it started: an eFuse read, a partition or full-flash dump, or a data partition read no longer keeps the device busy after you move on.

## 0.6.2 — 2026-10-10

- One-click flasher: a share menu copies the bundle's link or an `<iframe>` embed code; `&iframe` on a link is a compact flasher for other sites (the frame needs `allow="serial"`).

## 0.6.1 — 2026-10-07

- Remote devices: any `wss://` address is accepted, including named sessions (a device's serial) with a `?grant=`.

## 0.6.0 — 2026-10-05

- Monitor: timestamps as printed, readable (`boot+1m 02.345s`, full dates) or in local time (estimated for time since boot); hover one to see it as printed. Optional time since the previous line, and host arrival time.
- Monitor: right-click a line to copy it, hide or show only its tag, filter by its level, or search for the selection.
- Monitor: level filter chips, and a "show only these tags" mode.
- Monitor: a scrollbar marked with errors, warnings and reboots along its length; a button to stick to the bottom or not.

## 0.5.1 — 2026-10-02

- Flashing a bundle checks its images against the chip and its role files for conflicts first; dumped bundles include the bootloader.
- Flasher stub v1.3.0.

## 0.5.0 — 2026-09-30

- eFuses page: overview, key blocks, fields by category and raw blocks.

## 0.4.0 — 2026-09-29

- Relay: hand out the relay's own share link, and show the signed-in client.

## 0.3.1 — 2026-09-29

- Wider port picker, led by the identified chip and MAC; title menu linking to idftool.

## 0.3.0 — 2026-09-25

- Routes in the URL fragment (`#/flash?remote=…`); unversioned links open the latest version.

## 0.2.0 — 2026-09-25

- Share a device through a relay, and use one shared that way (RFC 2217).

## 0.1.0 — 2026-09-17

- First published version.
