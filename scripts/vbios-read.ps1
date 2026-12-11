<#
.SYNOPSIS
Read-only look at a Radeon card's firmware (IFWI / VBIOS) with AMD's own flashing tool. Writes nothing to the card.

.DESCRIPTION
Wrapper around AMDVBFlash ("AMD IFWI Flasher Tool", version 5.0.874 or newer for RX 9000 cards). The tool is not
part of this repository and must not be redistributed (see its licence); get it yourself and pass its path.
The script lists the adapters, shows the active and the inactive firmware partition, the IFWI and PSP boot loader
versions, saves a copy of the firmware next to the log and prints its hashes. With -Reference <image> it also lets
the tool compare the part number and the SHA-256 of the card's partitions with that image (still no write).

Notes from the documented case:
  - the tool needs administrator rights even for --version, installs its own kernel driver while it runs
    (it loaded with memory integrity / HVCI on) and runs a small OpenCL load to keep the GPU awake;
  - it asks for its licence to be accepted: pass -AcceptEula only if you have read and accept it (--show-EULA);
  - the card must be running in Windows with its driver; a card the firmware left in reset is invisible to it;
  - whole-file hashes of dumps of the same firmware differ between cards, so "my hash is not in a database" does not
    prove corruption; use the tool's own partition compare (-Reference).
Output: logs\vbios-<date-time>\read.log and card-ifwi.rom next to it. Do not publish the image: it is copyrighted.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File vbios-read.ps1 -ToolPath C:\tools\amdvbflash\amdvbflash.exe -AcceptEula
#>
param(
    [Parameter(Mandatory = $true)][string]$ToolPath,
    [switch]$AcceptEula,
    [int]$Device = -1,
    [string]$GpuDeviceId = '7550',
    [string]$Reference
)
$ErrorActionPreference = 'Continue'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Administrator rights are needed (the tool refuses to start without them).'; exit 1 }
if (-not (Test-Path -LiteralPath $ToolPath)) { Write-Host "Tool not found: $ToolPath"; exit 1 }
$dir = Join-Path $PSScriptRoot ('logs\vbios-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force $dir | Out-Null
$log = Join-Path $dir 'read.log'
function Say($m) {
    Write-Host $m
    $fs = [IO.File]::Open($log, 'Append', 'Write', 'ReadWrite')
    $w = New-Object IO.StreamWriter($fs, (New-Object Text.UTF8Encoding($false)))
    $w.WriteLine(('{0:HH:mm:ss.fff} {1}' -f (Get-Date), $m)); $w.Flush(); $fs.Flush($true); $w.Close()
}
function GpuState {
    $g = @(Get-PnpDevice -PresentOnly -Class Display -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like "PCI\VEN_1002&DEV_$GpuDeviceId*" })
    if ($g.Count -eq 0) { return 'not present' }
    '{0}/code{1}' -f $g[0].Status, [int](Get-PnpDeviceProperty -InstanceId $g[0].InstanceId -KeyName DEVPKEY_Device_ProblemCode -ErrorAction SilentlyContinue).Data
}
function Tool([string]$arguments, [int]$sec = 120) {
    $o = Join-Path $dir 'tool.out'; $e = Join-Path $dir 'tool.err'
    Remove-Item $o, $e -ErrorAction SilentlyContinue
    if ($AcceptEula) { $arguments = "$arguments --accept-EULA" }
    Say "> amdvbflash $arguments"
    $p = Start-Process $ToolPath -ArgumentList $arguments -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e -WorkingDirectory $dir
    $null = $p.Handle
    if (-not $p.WaitForExit($sec * 1000)) { Say "  still running after $sec s (PID $($p.Id)); stopping here"; return $null }
    $t = [string](Get-Content $o -Raw -ErrorAction SilentlyContinue) + [string](Get-Content $e -Raw -ErrorAction SilentlyContinue)
    foreach ($l in ($t -split "`r?`n")) { if ($l.Trim()) { Say "  $l" } }
    Say "  exit code $($p.ExitCode)"
    return $t
}
function StillOk([string]$after) {
    $s = GpuState
    if ($s -eq 'OK/code0') { return $true }
    Say "GPU state after ${after}: $s -> stopping"
    return $false
}

Say '=== Radeon firmware, read-only'
$sig = Get-AuthenticodeSignature -LiteralPath $ToolPath
Say ('tool: {0}, signature {1}, signer {2}' -f (Get-Item -LiteralPath $ToolPath).VersionInfo.FileVersion, $sig.Status, ($sig.SignerCertificate.Subject -replace '^CN=([^,]+).*', '$1'))
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Advanced Micro Devices') { Say 'The tool is not validly signed by AMD; not running it.'; exit 1 }
$s = GpuState; Say "GPU (1002:$GpuDeviceId) state: $s"
if ($s -ne 'OK/code0') { Say 'The card is not running in Windows; start it first.'; exit 1 }

if ($null -eq (Tool '--version' 60)) { exit 1 }
$list = Tool '-i' 120
if ($null -eq $list -or -not (StillOk 'the adapter list')) { exit 1 }
if ($Device -lt 0) {
    foreach ($l in ($list -split "`r?`n")) { if ($l -match '^\s*(\d+)\s' -and $l -match $GpuDeviceId) { $Device = [int]$Matches[1]; break } }
    if ($Device -lt 0) { Say 'Could not tell from the list which index is the card; rerun with -Device <index>.'; exit 2 }
}
Say "using adapter index $Device"
foreach ($a in @("-ai $Device --active", "-ai $Device --inactive", "--show --ifwi-version --device $Device", "--show --pspbl-version --device $Device")) {
    if ($null -eq (Tool $a 120)) { exit 1 }
    if (-not (StillOk $a)) { exit 1 }
}
$rom = Join-Path $dir 'card-ifwi.rom'
if ($null -eq (Tool ('-s {0} "{1}"' -f $Device, $rom) 600)) { exit 1 }
if (-not (StillOk 'saving the image')) { exit 1 }
if (Test-Path $rom) {
    $f = Get-Item $rom
    Say ('saved {0}: {1:N0} bytes, MD5 {2}, SHA1 {3}, SHA256 {4}' -f $f.Name, $f.Length, (Get-FileHash $rom -Algorithm MD5).Hash.ToLower(), (Get-FileHash $rom -Algorithm SHA1).Hash.ToLower(), (Get-FileHash $rom -Algorithm SHA256).Hash.ToLower())
}
if ($Reference -and (Test-Path -LiteralPath $Reference)) {
    Say "reference image: $Reference"
    [void](Tool ('--bios-file-info "{0}"' -f $Reference) 120)
    [void](Tool ('--checkpn --device {0} --ifwi-file "{1}"' -f $Device, $Reference) 120)
    [void](Tool ('--checkifwi --device {0} --ifwi-file "{1}"' -f $Device, $Reference) 300)
    [void](Tool ('--checkifwi --device {0} --ifwi-file "{1}" --inactive' -f $Device, $Reference) 300)
}
Say ('GPU state at the end: ' + (GpuState))
Say 'done'
