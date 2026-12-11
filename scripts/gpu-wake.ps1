<#
.SYNOPSIS
Starts an AMD Radeon card that the firmware left held in reset, from inside Windows, without a reboot.

.DESCRIPTION
Symptom this is for: after power-on the card gives no picture, POST takes about 80 s longer than usual, and in
Windows (running from the integrated GPU) Device Manager shows "AMD PCI Express Upstream Switch Port" with Code 12
while the Radeon itself is missing. In that state the firmware left the card's upstream bridge with Secondary Bus
Reset asserted, and pci.sys keeps a copy of that bridge configuration for the whole boot session.

One attempt:
  1. disable the slot's root port (the parent of the card's bridge), so the card leaves Windows cleanly;
  2. S3 sleep with an automatic wake timer: the card loses power and starts again, and nothing touches it on
     resume because its root port is disabled;
  3. clear Bridge Control in the copy of the firmware configuration that pci.sys keeps for this boot
     (HKLM\SYSTEM\CurrentControlSet\Enum\<root port>\Device Parameters\BiosConfig\DEV_xx&FUN_xx, offset 0x14);
     without this the bridge is started with the stale "legacy VGA + reset" requirements and fails with Code 12;
  4. enable the root port: Windows enumerates the card and the Radeon driver starts it;
  5. judge. "Started" in Plug and Play is not enough (it was once reported for a GPU whose chip did not answer),
     so success needs all of: the card survives a rescan, a Display device under the bridge is OK, no PCI device
     under the bridge has a problem code (the card's HDMI audio function only starts when the chip answers), and
     the same holds 20 s later.
After a failed attempt the next one starts from step 1. After the last failure the root port stays disabled until
the next start of Windows, where a startup task (GpuWakeGuard, SYSTEM) enables it again and deletes itself. The same
task repairs things if the PC is reset in the middle. On success the task is removed at once.

Requirements: a second way to see the desktop (integrated GPU or another card), S3 sleep (not Modern Standby),
wake timers allowed, administrator rights. The PC goes to sleep for about a minute per attempt and may hang if the
card misbehaves: save your work first.

The steps are the ones that revived an XFX RX 9070 XT on an ASUS X870E board on 2026-12-11. The automatic detection
of the bridge, its root port and the saved copy was added afterwards for publication and has only been dry-run.

.PARAMETER DryRun
Only show what was detected (bridge, root port, saved firmware copy and its Bridge Control). Changes nothing, needs
no administrator rights.

.PARAMETER RootPort
Instance id of the slot's root port, for the case where the card's bridge is not present at all (for example the
root port is still disabled after an interrupted run). Normally detected automatically.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File gpu-wake.ps1 -DryRun
.EXAMPLE
powershell -ExecutionPolicy Bypass -File gpu-wake.ps1 -Cycles 6
#>
[CmdletBinding()]
param(
    [int]$Cycles = 6,
    [int]$SleepSec = 30,
    [string]$BridgeHardwareId = 'VEN_1002&DEV_1478',
    [string]$RootPort,
    [switch]$DryRun
)
$ErrorActionPreference = 'Continue'
$guard = 'GpuWakeGuard'
$dumpDirs = "$env:WINDIR\LiveKernelReports\WATCHDOG", "$env:WINDIR\LiveKernelReports\AMD_WATCHDOG"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($BridgeHardwareId -notmatch '^VEN_([0-9A-Fa-f]{4})&DEV_([0-9A-Fa-f]{4})$') { Write-Host 'BridgeHardwareId must look like VEN_1002&DEV_1478'; exit 1 }
$vidBytes = [byte]("0x" + $Matches[1].Substring(2, 2)), [byte]("0x" + $Matches[1].Substring(0, 2))
$didBytes = [byte]("0x" + $Matches[2].Substring(2, 2)), [byte]("0x" + $Matches[2].Substring(0, 2))

$log = $null
if (-not $DryRun) {
    $dir = Join-Path $PSScriptRoot ('logs\wake-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Force $dir | Out-Null
    $log = Join-Path $dir 'wake.log'
}
function Say($m) {
    Write-Host $m
    if (-not $log) { return }
    # flushed to disk after every line, so the log survives a hang
    $fs = [IO.File]::Open($log, 'Append', 'Write', 'ReadWrite')
    $w = New-Object IO.StreamWriter($fs, (New-Object Text.UTF8Encoding($false)))
    $w.WriteLine(('{0:HH:mm:ss.fff} {1}' -f (Get-Date), $m)); $w.Flush(); $fs.Flush($true); $w.Close()
}
function Prop($id, $key) { (Get-PnpDeviceProperty -InstanceId $id -KeyName $key -ErrorAction SilentlyContinue).Data }
function Code($id) { [int](Prop $id 'DEVPKEY_Device_ProblemCode') }
function FindBridges { @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like "PCI\$BridgeHardwareId*" }) }
# present PCI devices at and below a device
function Tree([string]$root) {
    $list = New-Object System.Collections.ArrayList
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue($root)
    while ($queue.Count -gt 0) {
        $id = $queue.Dequeue()
        $d = Get-PnpDevice -InstanceId $id -ErrorAction SilentlyContinue
        if (-not $d -or -not $d.Present) { continue }
        if ($d.InstanceId -like 'PCI\*') { [void]$list.Add($d) }
        foreach ($c in @(Prop $id 'DEVPKEY_Device_Children')) { if ($c) { $queue.Enqueue($c) } }
    }
    , $list.ToArray()
}
function Describe($devs) {
    if (-not $devs -or @($devs).Count -eq 0) { return 'card not present' }
    (@($devs) | ForEach-Object { '{0}:{1}/code{2}' -f ((($_.InstanceId -split '\\')[1]) -replace '^VEN_(\w{4})&DEV_(\w{4}).*', '$1:$2'), $_.Status, (Code $_.InstanceId) }) -join ' '
}
function Alive($devs) {
    $devs = @($devs)
    if ($devs.Count -lt 3) { return $false }                                   # bridge, downstream port, GPU function
    if (@($devs | Where-Object { $_.Class -eq 'Display' }).Count -eq 0) { return $false }
    foreach ($d in $devs) { if ($d.Status -ne 'OK' -or (Code $d.InstanceId) -ne 0) { return $false } }
    return $true
}
function CardUnder([string]$rootPort) {
    foreach ($b in FindBridges) { if ((Prop $b.InstanceId 'DEVPKEY_Device_Parent') -eq $rootPort) { return (Tree $b.InstanceId) } }
    return @()
}
function SavedCopy([string]$rootPort) {
    $key = "Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Enum\$rootPort\Device Parameters\BiosConfig"
    $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
    if (-not $item) { return $null }
    foreach ($name in $item.GetValueNames()) {
        $v = $item.GetValue($name)
        if ($v -is [byte[]] -and $v.Length -ge 0x18 -and $v[0] -eq $vidBytes[0] -and $v[1] -eq $vidBytes[1] -and $v[2] -eq $didBytes[0] -and $v[3] -eq $didBytes[1]) {
            return [pscustomobject]@{ Key = $key; Name = $name; Data = $v }
        }
    }
    return $null
}
function BridgeControlText([byte[]]$v) {
    $bc = [int]$v[0x14] + 256 * [int]$v[0x15]
    $bits = @()
    if ($bc -band 0x04) { $bits += 'ISA' }
    if ($bc -band 0x08) { $bits += 'VGA' }
    if ($bc -band 0x10) { $bits += 'VGA16' }
    if ($bc -band 0x40) { $bits += 'SECONDARY BUS RESET' }
    '0x{0:X4}{1}' -f $bc, $(if ($bits.Count) { ' (' + ($bits -join ' + ') + ')' } else { '' })
}

# ---- detection -------------------------------------------------------------------------------------------------
$bridges = @(FindBridges)   # @() keeps a single result an array
Say ('bridges matching ' + $BridgeHardwareId + ': ' + $bridges.Count)
foreach ($b in $bridges) { Say ('  {0} | {1} | code {2} | parent {3}' -f $b.InstanceId, $b.Status, (Code $b.InstanceId), (Prop $b.InstanceId 'DEVPKEY_Device_Parent')) }
if (-not $RootPort) {
    $pick = @($bridges | Where-Object { (Code $_.InstanceId) -ne 0 })
    if ($pick.Count -eq 0) { $pick = $bridges }
    if ($pick.Count -gt 0) { $RootPort = [string](Prop $pick[0].InstanceId 'DEVPKEY_Device_Parent') }
}
if (-not $RootPort -or $RootPort -notlike 'PCI\*') {
    Say 'No bridge of the card is present, so its root port cannot be detected. If an interrupted run left the root port disabled, enable it in Device Manager (or wait for the next start of Windows) or pass -RootPort <instance id>.'
    exit 1
}
$rp = Get-PnpDevice -InstanceId $RootPort -ErrorAction SilentlyContinue
if (-not $rp) { Say "root port $RootPort not found"; exit 1 }
Say ('root port: {0} | {1}' -f $RootPort, $rp.Status)
$card = @(CardUnder $RootPort)
Say ('card now: ' + (Describe $card))
$copy = SavedCopy $RootPort
if ($copy) { Say ('saved firmware copy: value {0}, {1} bytes, Bridge Control {2}' -f $copy.Name, $copy.Data.Length, (BridgeControlText $copy.Data)) }
else { Say 'saved firmware copy for this bridge: not found under the root port' }
if (Alive $card) { Say 'The card is running (a Display device under the bridge is OK and nothing below the bridge has a problem code). Nothing to do.'; exit 0 }
if ($DryRun) {
    Say 'Dry run: nothing was changed.'
    Say ('administrator rights: ' + $isAdmin)
    Say 'sleep states reported by powercfg /a:'
    (powercfg /a 2>&1 | Out-String).Trim() -split "`r?`n" | ForEach-Object { Say ('  ' + $_) }
    exit 0
}
if (-not $isAdmin) { Say 'Administrator rights are needed (run PowerShell as administrator).'; exit 1 }
if (-not $copy) { Say 'Without the saved copy the stale configuration cannot be cleared; stopping before anything is changed.'; exit 1 }

Add-Type -Namespace GpuWake -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)] public static extern IntPtr CreateWaitableTimerW(IntPtr attr, bool manualReset, string name);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool SetWaitableTimer(IntPtr h, ref long due, int period, IntPtr fn, IntPtr arg, bool resume);
[DllImport("kernel32.dll")] public static extern bool CancelWaitableTimer(IntPtr h);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
[DllImport("powrprof.dll", SetLastError=true)] public static extern bool SetSuspendState(bool hibernate, bool force, bool wakeupEventsDisabled);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
'@
function ReadOut($path) { try { ([IO.File]::ReadAllText($path, [Text.Encoding]::Default)).Trim() -replace '\s+', ' ' } catch { '' } }
# pnputil with a time limit; its redirected output is in the ANSI code page
function Pnp([string]$arguments, [int]$timeoutSec = 180) {
    $out = Join-Path $dir 'pnputil.out'
    $p = Start-Process pnputil.exe -ArgumentList $arguments -PassThru -NoNewWindow -RedirectStandardOutput $out
    $null = $p.Handle
    if (-not $p.WaitForExit($timeoutSec * 1000)) { return "still running after $timeoutSec s" }
    return ('exit {0}: {1}' -f $p.ExitCode, (ReadOut $out))
}
function NewDumps([datetime]$since) {
    @(foreach ($p in $dumpDirs) { Get-ChildItem $p -Filter *.dmp -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since -or $_.CreationTime -ge $since } })
}
function PatchSavedCopy {
    $c = SavedCopy $RootPort
    if (-not $c) { Say 'saved copy not found'; return $false }
    $v = $c.Data
    if ($v[0x14] -eq 0 -and $v[0x15] -eq 0) { Say 'saved copy: Bridge Control already 0x0000'; return $true }
    $old = BridgeControlText $v
    $v[0x14] = 0; $v[0x15] = 0
    Set-ItemProperty -LiteralPath $c.Key -Name $c.Name -Value ([byte[]]$v) -Type Binary -ErrorAction Stop
    Say "saved copy: Bridge Control $old -> 0x0000"
    return $true
}
function GuardOn {
    $a1 = New-ScheduledTaskAction -Execute 'pnputil.exe' -Argument ('/enable-device "{0}"' -f $RootPort)
    $a2 = New-ScheduledTaskAction -Execute 'schtasks.exe' -Argument "/delete /tn $guard /f"
    $t = New-ScheduledTaskTrigger -AtStartup
    $p = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $guard -Action $a1, $a2 -Trigger $t -Principal $p -Force | Out-Null
}
function GuardOff { Unregister-ScheduledTask -TaskName $guard -Confirm:$false -ErrorAction SilentlyContinue }
function SleepS3([int]$sec) {
    $h = [GpuWake.Native]::CreateWaitableTimerW([IntPtr]::Zero, $true, $null)
    [long]$due = -10000000L * $sec
    $set = [GpuWake.Native]::SetWaitableTimer($h, [ref]$due, 0, [IntPtr]::Zero, [IntPtr]::Zero, $true)
    Say "wake timer armed: $set, in $sec s; going to sleep (S3)"
    $t0 = Get-Date
    $r = [GpuWake.Native]::SetSuspendState($false, $false, $false)
    $away = ((Get-Date) - $t0).TotalSeconds
    [void][GpuWake.Native]::SetThreadExecutionState([uint32]2147483651)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED
    [GpuWake.Native]::mouse_event(1, 1, 0, 0, [UIntPtr]::Zero); [GpuWake.Native]::mouse_event(1, -1, 0, 0, [UIntPtr]::Zero)   # turns the display on after a timer wake
    [void][GpuWake.Native]::CancelWaitableTimer($h); [void][GpuWake.Native]::CloseHandle($h)
    Say ('back from sleep: SetSuspendState={0}, away {1:N0} s' -f $r, $away)
    return $away
}

# ---- attempts --------------------------------------------------------------------------------------------------
Say "=== wake loop, cycles=$Cycles sleep=$SleepSec s"
Say ('backup of the saved copy: ' + ((reg export "HKLM\SYSTEM\CurrentControlSet\Enum\$RootPort\Device Parameters\BiosConfig" (Join-Path $dir 'BiosConfig-backup.reg') /y 2>&1 | Out-String).Trim()))
GuardOn; Say "startup guard task $guard registered"
$result = 'no success'
for ($c = 1; $c -le $Cycles; $c++) {
    Say "--- attempt $c of $Cycles"
    Say ('disable root port: ' + (Pnp ('/disable-device "{0}"' -f $RootPort)))
    Start-Sleep -Seconds 3
    $away = SleepS3 $SleepSec
    if ($away -lt 8) { $result = 'the PC did not go to sleep (S3 unavailable or refused)'; Say $result; break }
    Start-Sleep -Seconds 6
    if (-not (PatchSavedCopy)) { $result = 'saved copy missing'; break }
    $t0 = Get-Date
    $enOut = Join-Path $dir 'enable.out'
    $en = Start-Process pnputil.exe -ArgumentList ('/enable-device "{0}"' -f $RootPort) -PassThru -NoNewWindow -RedirectStandardOutput $enOut
    $null = $en.Handle
    Say 'enable root port: started'
    $seen = @{}
    while (-not $en.HasExited -and ((Get-Date) - $t0).TotalSeconds -lt 200) {
        Start-Sleep -Seconds 2
        foreach ($f in NewDumps $t0) { if (-not $seen.ContainsKey($f.FullName)) { $seen[$f.FullName] = 1; Say ('  +{0:N0} s: new live dump {1}\{2}' -f ((Get-Date) - $t0).TotalSeconds, $f.Directory.Name, $f.Name) } }
    }
    $ok = $false; $fail = $null
    if (-not $en.HasExited) { $fail = 'enable still pending after 200 s' }
    else {
        Say ('enable returned after {0:N0} s: exit {1}: {2}' -f ((Get-Date) - $t0).TotalSeconds, $en.ExitCode, (ReadOut $enOut))
        Say ('  state: ' + (Describe (CardUnder $RootPort)))
        Say ('  rescan: ' + (Pnp '/scan-devices' 120))
        Start-Sleep -Seconds 5
        $card = @(CardUnder $RootPort)
        Say ('  state after rescan: ' + (Describe $card))
        if (Alive $card) {
            Start-Sleep -Seconds 20
            $card = @(CardUnder $RootPort)
            if (Alive $card) { $ok = $true } else { $fail = 'did not stay up for 20 s: ' + (Describe $card) }
        }
        else { $fail = 'card not running: ' + (Describe $card) }
    }
    if ($ok) { $result = "SUCCESS in attempt $c"; Say $result; break }
    Say "attempt $c failed: $fail"
}
if ($result -like 'SUCCESS*') {
    GuardOff
    Say ('final state: ' + (Describe (CardUnder $RootPort)))
    Say 'Guard task removed; the card is running. Restart Windows (restart, not shut down) so that the firmware starts the card itself.'
}
else {
    Say ('final: disable root port: ' + (Pnp ('/disable-device "{0}"' -f $RootPort)))
    Say "result: $result. The root port stays disabled until the next start of Windows; the guard task enables it then."
}
[void][GpuWake.Native]::SetThreadExecutionState([uint32]2147483648)
Say 'done'
