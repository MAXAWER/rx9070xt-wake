<#
.SYNOPSIS
Read-only check for the "Radeon held in reset by the firmware" state. Changes nothing, needs no administrator rights.

.DESCRIPTION
Prints what is needed to tell whether a PC is in the state described in the README:
  1. the display adapters Windows has started;
  2. the card's internal bridge ("AMD PCI Express Upstream Switch Port", 1002:1478), its problem code and what is
     below it;
  3. the copy of the firmware's bridge configuration that pci.sys keeps for this boot, with Bridge Control decoded
     (SECONDARY BUS RESET set = the firmware left the card in reset);
  4. how long the firmware took (POST) on the last boots;
  5. which UEFI drivers the firmware loaded on the last boots according to the measured-boot logs (a line with
     PciRoot/Pci(...)/Offset(...) is an option ROM of a card; if the Radeon's line is missing on the slow boots,
     the firmware never got as far as running the card's own GOP). Needs tcg-parse.ps1 next to this script and a
     TPM; the logs may need administrator rights on some systems.
Paste the output when asking for help: it has no user names, but it does list hardware ids.
#>
param([int]$Boots = 12, [string]$BridgeHardwareId = 'VEN_1002&DEV_1478')
$ErrorActionPreference = 'SilentlyContinue'
function Prop($id, $key) { (Get-PnpDeviceProperty -InstanceId $id -KeyName $key -ErrorAction SilentlyContinue).Data }
function Code($id) { [int](Prop $id 'DEVPKEY_Device_ProblemCode') }
function Tree([string]$root, [int]$depth = 0) {
    $d = Get-PnpDevice -InstanceId $root -ErrorAction SilentlyContinue
    if (-not $d -or -not $d.Present -or $d.InstanceId -notlike 'PCI\*') { return }
    '{0}{1} | {2} | code {3} | {4}' -f ('  ' * ($depth + 1)), $d.FriendlyName, $d.Status, (Code $d.InstanceId), $d.InstanceId
    foreach ($c in @(Prop $root 'DEVPKEY_Device_Children')) { if ($c) { Tree $c ($depth + 1) } }
}
if ($BridgeHardwareId -notmatch '^VEN_([0-9A-Fa-f]{4})&DEV_([0-9A-Fa-f]{4})$') { 'BridgeHardwareId must look like VEN_1002&DEV_1478'; exit 1 }
$vid = [byte]("0x" + $Matches[1].Substring(2, 2)), [byte]("0x" + $Matches[1].Substring(0, 2))
$did = [byte]("0x" + $Matches[2].Substring(2, 2)), [byte]("0x" + $Matches[2].Substring(0, 2))

'=== 1. display adapters'
Get-PnpDevice -PresentOnly -Class Display | ForEach-Object { '  {0} | {1} | code {2} | {3}' -f $_.FriendlyName, $_.Status, (Code $_.InstanceId), $_.InstanceId }

'=== 2. the card''s bridge and what is below it'
$bridges = @(Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like "PCI\$BridgeHardwareId*" })
if ($bridges.Count -eq 0) { '  no present device matches ' + $BridgeHardwareId + ' (card absent, its root port disabled, or a card without this bridge)' }
$verdict = @()
foreach ($b in $bridges) {
    Tree $b.InstanceId
    $parent = [string](Prop $b.InstanceId 'DEVPKEY_Device_Parent')
    '  parent (root port): ' + $parent
    '=== 3. firmware configuration saved by pci.sys for this bridge'
    $key = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$parent\Device Parameters\BiosConfig"
    $item = Get-Item -LiteralPath $key
    $found = $false
    if ($item) {
        foreach ($name in $item.GetValueNames()) {
            $v = $item.GetValue($name)
            if ($v -is [byte[]] -and $v.Length -ge 0x18 -and $v[0] -eq $vid[0] -and $v[1] -eq $vid[1] -and $v[2] -eq $did[0] -and $v[3] -eq $did[1]) {
                $found = $true
                $bc = [int]$v[0x14] + 256 * [int]$v[0x15]
                $bits = @(); if ($bc -band 0x04) { $bits += 'ISA' }; if ($bc -band 0x08) { $bits += 'VGA' }; if ($bc -band 0x10) { $bits += 'VGA16' }; if ($bc -band 0x40) { $bits += 'SECONDARY BUS RESET' }
                '  {0}: command 0x{1:X2}{2:X2}, Bridge Control 0x{3:X4} {4}, secondary/subordinate bus {5}/{6}' -f $name, $v[0x0F], $v[0x0E], $bc, $(if ($bits.Count) { '(' + ($bits -join ' + ') + ')' } else { '(none of ISA, VGA, reset)' }), $v[0x16], $v[0x17]
                if (($bc -band 0x40) -and (Code $b.InstanceId) -ne 0) { $verdict += 'MATCH: the bridge has a problem code and the firmware left Secondary Bus Reset asserted on it. This is the state gpu-wake.ps1 is for.' }
                elseif ($bc -band 0x40) { $verdict += 'The saved copy has Secondary Bus Reset set but the bridge has no problem code now.' }
            }
        }
    }
    if (-not $found) { '  no saved copy for this bridge under ' + $key }
    if ((Code $b.InstanceId) -eq 0 -and -not ($verdict -match 'MATCH')) { $verdict += 'The bridge is started without a problem code.' }
}

'=== 4. firmware time (POST) on the last boots; in the documented case 25-30 s was normal and 105-110 s meant "card not started"'
Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Boot'; Id = 30 } -MaxEvents $Boots | Sort-Object TimeCreated | ForEach-Object {
    $x = [xml]$_.ToXml(); $h = @{}; foreach ($d in $x.Event.EventData.Data) { $h[$d.Name] = $d.'#text' }
    '  {0:yyyy-MM-dd HH:mm:ss}  POST {1,7:N1} s' -f $_.TimeCreated, ([double]$h['LoadOSImageStart'] / 1000)
}

'=== 5. UEFI drivers loaded by the firmware on the last boots (measured-boot logs)'
$parser = Join-Path $PSScriptRoot 'tcg-parse.ps1'
$logs = @(Get-ChildItem "$env:WINDIR\Logs\MeasuredBoot\*.log" | Sort-Object LastWriteTime | Select-Object -Last $Boots | ForEach-Object { $_.FullName })
if (-not (Test-Path $parser)) { '  tcg-parse.ps1 not found next to this script' }
elseif ($logs.Count -eq 0) { '  no measured-boot logs (no TPM, or no access without administrator rights)' }
else { try { & $parser -Path $logs 2>&1 | ForEach-Object { '  ' + $_ } } catch { '  could not read the logs: ' + $_.Exception.Message } }

'=== summary'
if ($verdict.Count) { $verdict | Select-Object -Unique | ForEach-Object { '  ' + $_ } } else { '  nothing conclusive: see the sections above' }
