# Radeon RX 9070 XT that stops starting at power-on: diagnosis and a wake-up from Windows

[Русская версия](README.ru.md)

Notes and scripts from one real case (December 2026). An XFX Radeon RX 9070 XT stopped starting: black screen,
a POST that took 80 seconds longer than usual, and the card missing in Windows. It looked like a dead card. It was
not: the card could be started from inside Windows, and after that it started normally again on its own, including
from a full power-off. Nothing was repaired and no firmware was flashed.

This is a single case, not a vendor procedure. Read [Limits](#limits) before running anything.

## Symptoms

- No picture from the card after power-on; the firmware setup does not list it.
- POST takes much longer than normal (here 105-110 s instead of 25-30 s).
- With a monitor on the motherboard output, Windows boots from the integrated GPU. Device Manager shows
  **AMD PCI Express Upstream Switch Port** with **Code 12** ("cannot find enough free resources") and no Radeon.
- It came after a period of hard freezes and forced resets of the PC.
- It did not depend on the slot, the power supply, the PCIe generation, the VBIOS switch position or the
  motherboard BIOS version, and (owner's observation) the card behaved the same way in a second PC.

## Is this your case?

Run the read-only check (no administrator rights, changes nothing):

```powershell
powershell -ExecutionPolicy Bypass -File scripts\diagnose.ps1
```

It matches when all three are true:

1. the card's bridge (`PCI\VEN_1002&DEV_1478`) has problem code 12;
2. the saved firmware configuration of that bridge shows **Bridge Control 0x005F (… SECONDARY BUS RESET)**:
   the firmware left the card held in reset;
3. on the slow boots the measured-boot log has no option-ROM driver line for the card
   (`PciRoot(0)/Pci(…)/…/Offset(…)`), while good boots have one: the firmware never got as far as running the
   card's own GOP.

Sample output from the documented PC, three failing boots followed by three good ones:

```
=== 4. firmware time (POST) on the last boots
  2026-12-11 20:26:26  POST   106.3 s
  2026-12-11 20:38:04  POST   108.5 s
  2026-12-11 21:37:37  POST   107.7 s
  2026-12-11 23:07:17  POST    26.4 s
  2026-12-11 23:08:54  POST    25.4 s
  2026-12-11 23:29:07  POST    26.3 s
=== 5. UEFI drivers loaded by the firmware on the last boots (measured-boot logs)
  12-11 21:37:40 0090 109629b | fw AEB42A24AAC4 | crtm D681837B3B8F | drivers 0 | authorities 1
  12-11 23:07:20 0091 119996b | fw AEB42A24AAC4 | crtm D681837B3B8F | drivers 1 | authorities 2
        driver: PCR2 size 18808 | PciRoot(0)/Pci(1,1)/Pci(0,0)/Pci(0,0)/Pci(0,0)/Offset(E660-1C7FF)
```

## The recovery that worked

You need a way to see the desktop without the card (integrated GPU or a second card), S3 sleep, and administrator
rights. Save your work: the PC sleeps for about a minute and can hang if the card misbehaves.

1. Monitor on the motherboard output, boot Windows.
2. See what the script would act on, without changing anything:
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\gpu-wake.ps1 -DryRun
   ```
3. Run it from an elevated PowerShell:
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\gpu-wake.ps1
   ```
   It disables the slot's root port, puts the PC into S3 with a wake timer (the card loses power and starts again
   without the firmware touching it), clears the stale bridge configuration that Windows keeps for this boot,
   enables the root port and checks that the card really runs. Up to six attempts; here the first one worked.
4. **Restart** Windows (restart, not shut down). After a warm restart the firmware started the card by itself.
5. After that, a full shutdown and cold start worked as well, and the monitor could go back to the card.

What it looked like here:

| Step | POST | Card's GOP loaded by firmware | Card in Windows |
|---|---|---|---|
| 15 boots before the wake | 105-110 s | no | bridge Code 12, no GPU |
| wake from Windows (no reboot) | n/a | n/a | GPU, audio and both bridges OK |
| warm restart, twice | 25-26 s | yes | OK from boot |
| full shutdown, cold start | 26 s | yes | OK from boot |

After the wake a 4.5-minute VRAM and compute test (memtest_vulkan) passed without errors, and the load drop at
its end was clean.

## What did not help

Forcing PCIe Gen3, the other x16 slot, a second power supply, both VBIOS switch positions, primary video set to
PCIE or IGFX, CSM off, Above 4G decoding and Resizable BAR on, two motherboard BIOS versions, removing and
rescanning the device, disabling and enabling the root port without the sleep step, and
`bcdedit /set usefirmwarepcisettings`.

## Why it works, in short

In the failing state the firmware finds the card, assigns resources, then leaves the card's upstream bridge with
Secondary Bus Reset asserted and gives up after about 80 s. Windows inherits that and, worse, keeps a copy of the
bridge configuration for the whole session, so even a card that has been reset again is refused with Code 12.
S3 power-cycles the card without the firmware's early access; with the root port disabled nothing touches the
card until Windows enumerates it once, cleanly, and the Radeon driver initialises it itself.
Details, register values and the registry format are in [docs/FINDINGS.md](docs/FINDINGS.md).

## Firmware

The firmware was read (not written) with AMD's own tool, AMDVBFlash 5.0.905, using `scripts\vbios-read.ps1`:
flash test passed, the active and the inactive partition hold the same version, and the saved image is
byte-identical to the verified TechPowerUp database entry for this board (113-EXT108832-100). So this was **not**
a corrupted VBIOS.

A newer revision for the same board exists (113-EXT108832-102). **Do not try to flash it with the official
tool.** We did: the card refused the image because the part number differs, the attempt left the spare firmware
partition invalid, and after that the tool refused every further write, including the card's own image. The card
still works from its active partition. Details in [docs/FINDINGS.md](docs/FINDINGS.md#6-firmware).

## Limits

- One card, one investigation. Why the card entered this state is not proven. The working theory is that it is
  a state the card keeps across power-off (it survived a move to another PC), that hard resets while the card was
  active put it there, and that one complete start by the driver cleared it.
- `gpu-wake.ps1` was generalised for publication: the detection of the bridge, its root port and the saved copy
  is new code that has been dry-run on a healthy card only. The wake sequence itself is the one that worked.
- The first attempt failed. It differed from the working one in three ways: the root port was enabled during
  sleep, the driver start came 12 minutes after power-on instead of about 10 seconds, and a hardware-info tool
  had read the card's configuration space in between. Which of these mattered is unknown.
- In the session where the card was hot-added, creating a Direct3D device on it hung until Windows was
  restarted. Restart right after a successful wake.
- Needs S3. On Modern Standby systems sleep does not cut power to the slot.
- Without an integrated GPU or a second card you cannot see the desktop to run any of this.
- The scripts disable a PCI root port and edit a registry value under `HKLM\SYSTEM\CurrentControlSet\Enum`.
  A startup task re-enables the root port if a run is interrupted. Use at your own risk.

## Contents

| File | Purpose | Admin |
|---|---|---|
| `scripts/diagnose.ps1` | read-only check for this state | no |
| `scripts/gpu-wake.ps1` | the wake sequence (`-DryRun` to only detect) | yes |
| `scripts/tcg-parse.ps1` | reads measured-boot logs: firmware image digest, UEFI drivers loaded, Secure Boot authorities | no |
| `scripts/gpu-d3d-test.ps1` | lists DXGI adapters and creates a Direct3D 11 device on the card | no |
| `scripts/adl-probe.ps1` | card telemetry through the AMD driver (ADL) | no |
| `scripts/vbios-read.ps1` | read-only firmware check with AMDVBFlash (tool not included) | yes |
| `docs/FINDINGS.md` | the evidence and the technical details | |

## Environment of the documented case

ASUS ROG STRIX X870E-E GAMING WIFI (BIOS 2503 and 2604), Ryzen 7 9850X3D with its integrated GPU enabled,
XFX Radeon RX 9070 XT (PCI 1002:7550, subsystem 1EAE:8811, board G29201, VBIOS 113-EXT108832-100),
Windows 11 build 26300, Adrenalin 26.11.2, Secure Boot on, memory integrity on.

## Licence

MIT, see [LICENSE](LICENSE). AMDVBFlash and firmware images are not part of this repository.
