# Findings

What was measured, in the order that led to the fix. Everything here comes from one PC and one card; the
hypothesis at the end is marked as such.

## Setup

- Board: ASUS ROG STRIX X870E-E GAMING WIFI. The failure was the same on BIOS 2604 and after going back to 2503.
- CPU: Ryzen 7 9850X3D, integrated GPU enabled (this is what made the diagnosis possible).
- Card: XFX Radeon RX 9070 XT, PCI 1002:7550 rev C0, subsystem 1EAE:8811, board G29201,
  VBIOS 113-EXT108832-100 (023.008.000.068.000001, built 2024-12-04). The card has an internal PCIe switch:
  upstream port 1002:1478, downstream port 1002:1479, then the GPU and its HDMI audio function 1002:AB40.
- Windows 11 build 26300, Adrenalin 26.11.2 (32.0.32029.2010), Secure Boot on, memory integrity (HVCI) on.

## 1. What the firmware left behind

PCI configuration space, dumped from Windows while the card was "missing":

| Device | State |
|---|---|
| Root port 0:1.1 (slot PCIEX16_1) | link Gen5 x16, data link active, presence detect set, Bridge Control 0x0000, buses 1..3 |
| Card upstream port 1:0.0 (1002:1478) | D0, Command 0x0547, secondary/subordinate bus 2/3, memory window 1 MB, prefetchable window 16 GB + 256 MB, **Bridge Control 0x005F** |
| 2:0.0, 3:0.0, 3:0.1 | no answer |

- Bridge Control 0x005F = ISA + VGA + VGA 16-bit + **Secondary Bus Reset asserted** (plus the two error-response
  bits). The GPU behind the bridge is held in hot reset.
- The prefetchable window is sized for the GPU's resized BARs, so the firmware did see and size the GPU earlier
  in the same boot. It lost the card afterwards.
- AER on the upstream port: Unsupported Request, header log `05080001 0000000F 03000000`: a configuration read of
  bus 3, device 0, function 0, register 0. Something reset the GPU and then polled its vendor id.
- SMBIOS type 9 reports the x16 slot as "available": the firmware considers it empty.
- Board rails were normal (12.10 / 5.00 / 3.36 V); zero lane errors, zero WHEA events.

## 2. What the firmware did on each boot

Windows keeps the TPM event log of every boot in `C:\Windows\Logs\MeasuredBoot`. `scripts/tcg-parse.ps1` reads
it. Useful events:

- `EV_EFI_PLATFORM_FIRMWARE_BLOB2` in PCR0: its digest changes with the BIOS version, which dates BIOS changes.
- `EV_EFI_BOOT_SERVICES_DRIVER` in PCR2: every option ROM the firmware loaded, with its device path. The card's
  GOP is `PciRoot(0)/Pci(1,1)/Pci(0,0)/Pci(0,0)/Pci(0,0)/Offset(E660-1C7FF)`, image size 0x18808.
- `EV_EFI_VARIABLE_AUTHORITY` in PCR7: with Secure Boot on, the certificate that authorised each image
  ("Microsoft Corporation UEFI CA 2011" for the GOP).

Result over 93 boots:

| Period | Boots | Card's GOP loaded |
|---|---|---|
| first four days | 50 | 50 |
| one day, after a night of crashes | 9 | 5 |
| next three days | 11 | 11 |
| from a session that died 48 s after boot until the wake | 15 | 0 |
| after the wake (two warm restarts, one cold start) | 3 | 3 |

Five further boots are left out: two with no card in the slot and three with a different card.

On the boots without the GOP, POST took 105-110 s (twice about 160 s) instead of 25-34 s, and Windows logged
Kernel-PnP event 1021 for the card's bridge. So the firmware did not get as far as loading the card's option ROM:
the card stopped answering during the firmware's own PCI phase, before any GOP or driver code ran.

Secure Boot was ruled out: the PK, KEK, db and dbx digests are identical in good and bad boots of the same day,
and another card's GOP (an RX 7900 XTX in the same slot) was accepted under the same variables.

## 3. Why Windows could not use a card that had been reset again

The bridge shows Code 12, status 0xC0000018 (conflicting addresses). Its boot configuration contains the legacy
VGA ranges (A0000-BFFFF, 3B0-3BB, 3C0-3DF), the root port has none, so the bridge cannot be given them.

Those requirements do not come from the hardware as it is now. `pci.sys` saves the configuration the firmware
left for every slot once per boot and builds requirements from that copy:

- written by `pci!PciSaveSlotInformation`, read by `pci!PciBuildRequirementsList` through
  `pci!PciGetSavedSlotInformation` (public symbols);
- location: `HKLM\SYSTEM\CurrentControlSet\Enum\<parent bridge>\Device Parameters\BiosConfig`, value
  `DEV_xx&FUN_xx`, 288 bytes of REG_BINARY;
- layout: vendor/device id at 0x00, revision and class at 0x04, subsystem at 0x08, header type at 0x0C,
  Command at 0x0E, Status at 0x10, **Bridge Control at 0x14**, secondary and subordinate bus at 0x16/0x17, then
  20-byte resource descriptors;
- legacy VGA ranges are added to a bridge's requirements when bit 3 of the saved Bridge Control is set;
- the value is rewritten on every boot, and is **not** refreshed by removing and rescanning the device or by
  disabling and enabling the root port.

So after the card had been power-cycled and its real Bridge Control was 0, Windows still demanded VGA ranges and
refused the bridge. Clearing the two Bridge Control bytes in the saved copy and re-enumerating fixed that. The
change lasts until the next boot.

## 4. Power-cycling the card without the firmware

S3 sleep removes slot power; on resume the firmware does not enumerate PCI or run option ROMs (firmware resume
took 6.4 s, no 80 s wait). After a wake the bridge's real Bridge Control was 0x0000 and 2:0.0, 3:0.0 (1002:7550)
and 3:0.1 (1002:AB40) answered, internal link Gen5 x16.

### Attempt 1: failed

Root port enabled during sleep. After the wake the card answered on the bus for 12 minutes; a hardware-info tool
dumped configuration space three times; the bridge stayed in Code 12 because of the saved copy. After patching
the copy and re-enabling the root port: bridges started, the Radeon driver loaded, then a live dump 0x1B0
(VIDEO_MINIPORT_FAILED_LIVEDUMP, start device failed, 0xC0000001), the HDMI audio function failed with Code 10
after 95 s, and a rescan found the whole card gone from the bus. The PC froze a few minutes later.

### Attempt 2: worked

Root port disabled before sleep, so nothing touched the card on resume. Sleep 79 s, saved copy patched 6 s after
resume, root port enabled: `pnputil /enable-device` returned in 4 s (not 103 s), bridge, downstream port, GPU
and audio function all OK, and they survived a rescan.

Differences between the two: root port state during sleep, time between power-on and the driver's start
(12 minutes against about 10 seconds), and the configuration-space dumps in between. Not separated.

### The hot-added session

Without a monitor on the card, the card idled with the core rail at about 37 mV and clock 0. In this session
`D3D11CreateDevice` on the card and `dxdiag` hung in the driver. After a restart the same idle reading is
normal and device creation takes about 50 ms, so the hang belonged to the hot-added session. Restart after a
successful wake.

## 5. After the wake

- Warm restart, twice: POST 25-26 s, GOP loaded by the firmware, card OK from boot.
- Full shutdown and cold start: POST 26 s, GOP loaded, card OK.
- memtest_vulkan on the card for about 4.5 minutes: every iteration passed; under load 3.39 GHz, core 1.18 V,
  46-65 C; the load drop at the end was clean.

## 6. Firmware

Read with AMDVBFlash 5.0.905 (`scripts/vbios-read.ps1`), nothing written:

- flash IS25WP016D, 2 MB, test passed; the tool's driver loads with HVCI on;
- partition A active, partition B inactive, both 113-EXT108832-100, byte-identical to each other;
- the saved 2 MB image is byte-identical to the verified TechPowerUp entry for this board, so the firmware was
  not corrupted;
- several other uploads of the same firmware in that database have different file hashes, so a whole-file hash
  is not a valid integrity test; the tool's `--checkifwi` compares partitions.

Layout seen in the image (useful for anyone who diffs a dump taken in the failing state):

| Offset | Content |
|---|---|
| 0x000000 | signature AA 55 AA 55, pointers to two small directories at 0x2000 and 0x3000 |
| 0x012000, 0x013000 | two 32-byte slot records: boot priority (2 and 1), retry counters (0), slot address (0x20000 and 0x100000), slot size 0xE0000 |
| 0x020000 | partition A: directory with 43 entries, VBIOS at +0x20000, GOP at +0x2E600 |
| 0x100000 | partition B, same layout |
| 0x1E0000 | 64 KB area referenced by both partitions with an absolute address; all zeros in this dump |

A newer revision for the same board exists (113-EXT108832-102, built 2025-05-06); no change log for it was
found. Compared with -100 it has the same layout, and almost all of the roughly 180 KB that differ per partition
are in the PSP boot loader and PSP secure OS entries; the VBIOS block differs by 36 bytes and the GOP is the same.

### Do not try to flash a different part number with the official tool

We tried to write -102 over -100 with AMDVBFlash 5.0.905 (`-p 0 <image>`). What happened:

1. The tool printed both part numbers and "Flashing in Progress", then at once "Failed to flash the VBIOS",
   error 0xd000000d. Its exit code was still 0.
2. Two 4 KB sectors were erased before the refusal: the slot record of the inactive partition (0x13000) and the
   sector at 0x7000. The inactive partition was now invalid; the active one was untouched.
3. Until the next reset the card's PSP refused every query ("Failed to retrieve IFWI information",
   error 0xa0000168).
4. After a reset the card booted normally from the active partition, but the tool refused **every** later write
   with "Invalid gpu index" (0x80070057), before touching the card: the same image with `--fp` or `-fp`, and even
   the card's own saved -100 image. The spare partition could not be repaired with this tool.

Result: the card works from its one valid partition, the spare partition of that BIOS chip is lost, and the
official tool can no longer write to it. The remaining ways back are the card's second BIOS switch position or
an external SPI programmer. Reading with this tool is safe; writing an image with a different part number is not.

## Hypothesis

Not proven. The "does not start" state survived power-off and a move to another PC, so the card keeps it
somewhere. It set in after hard resets while the card was active, and it cleared after one complete start by
the Windows driver followed by clean restarts. The slot records and the shared area above are where such state
could live. A dump taken right after a wake from the failing state, compared with a dump from the healthy
state, would settle it; this was not possible here because the first good dump was taken after the recovery.

## Ruled out along the way

PCIe link quality (Gen5 x16 with zero errors; Gen3 forced; a Gen4 slot), power supply (two units), slot, VBIOS
switch position, motherboard BIOS version, Secure Boot, a corrupted VBIOS, overheating (the card was at room
temperature).

## Mistakes worth not repeating

- Calling the card dead from the symptoms. A card that answers configuration reads after a power cycle is worth
  one clean start attempt.
- Trusting Plug and Play's "started" for the GPU. Check the audio function and rescan.
- Reading the idle telemetry (core at 37 mV) as a fault. It is this card's normal idle state.
- Probing hardware with other tools between the power cycle and the driver's first start.
