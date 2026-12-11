# Reads Windows measured-boot logs (C:\Windows\Logs\MeasuredBoot\*.log, TCG2 event log format) and prints the
# firmware-phase events that show what the BIOS did on that boot: which firmware image ran (digest of the PCR0
# firmware blob, so a BIOS version change is visible), every UEFI image it loaded with its device path (an option
# ROM of a PCI card shows up as PciRoot/Pci(...)/Offset), the Secure Boot authorities used and the Secure Boot
# variables. Read-only. Output is ASCII on purpose (Windows PowerShell reads BOM-less scripts as ANSI).
# Usage: tcg-parse.ps1 -Path <log>[,<log>...] [-Detail]
param([string[]]$Path, [switch]$Detail)
$ErrorActionPreference = 'Stop'
$names = @{ '00000001' = 'POST_CODE'; '00000003' = 'NO_ACTION'; '00000004' = 'SEPARATOR'; '00000005' = 'ACTION'; '00000006' = 'EVENT_TAG'; '00000008' = 'S_CRTM_VERSION'
    '0000000C' = 'COMPACT_HASH'; '0000000D' = 'IPL'; '80000001' = 'VARIABLE_DRIVER_CONFIG'; '80000002' = 'VARIABLE_BOOT'; '80000003' = 'BOOT_SERVICES_APPLICATION'
    '80000004' = 'BOOT_SERVICES_DRIVER'; '80000005' = 'RUNTIME_SERVICES_DRIVER'; '80000006' = 'GPT_EVENT'; '80000007' = 'EFI_ACTION'; '80000008' = 'PLATFORM_FIRMWARE_BLOB'
    '80000009' = 'HANDOFF_TABLES'; '8000000A' = 'PLATFORM_FIRMWARE_BLOB2'; '8000000B' = 'HANDOFF_TABLES2'; '8000000C' = 'VARIABLE_BOOT2'; '800000E0' = 'VARIABLE_AUTHORITY' }
function Hex([byte[]]$b, [int]$o, [int]$n) { if ($n -le 0) { return '' }; -join ($b[$o..($o + $n - 1)] | ForEach-Object { '{0:X2}' -f $_ }) }
function DevPath([byte[]]$b, [int]$o, [int]$len) {
    $end = $o + $len; $parts = @()
    while ($o + 4 -le $end) {
        $t = $b[$o]; $s = $b[$o + 1]; $l = [BitConverter]::ToUInt16($b, $o + 2)
        if ($l -lt 4 -or $t -eq 0x7F) { break }
        if ($t -eq 1 -and $s -eq 1) { $parts += ('Pci({0:X},{1:X})' -f $b[$o + 5], $b[$o + 4]) }
        elseif ($t -eq 1 -and $s -eq 3) { $parts += ('MemoryMapped({0:X}-{1:X})' -f [BitConverter]::ToUInt64($b, $o + 8), [BitConverter]::ToUInt64($b, $o + 16)) }
        elseif ($t -eq 2 -and $s -eq 1) { $parts += ('PciRoot({0:X})' -f [BitConverter]::ToUInt32($b, $o + 8)) }
        elseif ($t -eq 4 -and $s -eq 4) { $parts += ('File(' + [Text.Encoding]::Unicode.GetString($b, $o + 4, $l - 4).TrimEnd([char]0) + ')') }
        elseif ($t -eq 4 -and $s -eq 6) { $parts += ('FvFile(' + ([guid]([byte[]]$b[($o + 4)..($o + 19)])) + ')') }
        elseif ($t -eq 4 -and $s -eq 7) { $parts += ('Fv(' + ([guid]([byte[]]$b[($o + 4)..($o + 19)])) + ')') }
        elseif ($t -eq 4 -and $s -eq 8) { $parts += ('Offset({0:X}-{1:X})' -f [BitConverter]::ToUInt64($b, $o + 8), [BitConverter]::ToUInt64($b, $o + 16)) }
        elseif ($t -eq 4 -and $s -eq 1) { $parts += 'HD' }
        else { $parts += ('Node(t{0},s{1},l{2})' -f $t, $s, $l) }
        $o += $l
    }
    $parts -join '/'
}
function CertNames([byte[]]$b, [int]$o, [int]$len) {
    $txt = [Text.Encoding]::ASCII.GetString($b, $o, $len)
    ([regex]::Matches($txt, '[\x20-\x7E]{6,}') | ForEach-Object { $_.Value } | Where-Object { $_ -match 'CA|PCA|Root|UEFI|ROM|KEK' } | Select-Object -Unique) -join ' ; '
}
foreach ($p in $Path) {
    $b = [IO.File]::ReadAllBytes($p)
    $es0 = [int][BitConverter]::ToUInt32($b, 28); $e0 = 32
    $nAlg = [int][BitConverter]::ToUInt32($b, $e0 + 24); $dsz = @{}
    for ($i = 0; $i -lt $nAlg; $i++) { $dsz[[int][BitConverter]::ToUInt16($b, $e0 + 28 + 4 * $i)] = [int][BitConverter]::ToUInt16($b, $e0 + 30 + 4 * $i) }
    $o = 32 + $es0; $n = 0; $lines = @(); $fw = @(); $drv = @(); $auth = @(); $vars = @(); $crtm = ''; $seps = 0; $types = @{}
    while ($o + 16 -le $b.Length) {
        $pcr = [BitConverter]::ToUInt32($b, $o); $type = [BitConverter]::ToUInt32($b, $o + 4); $cnt = [int][BitConverter]::ToUInt32($b, $o + 8); $q = $o + 12
        if ($cnt -eq 0 -or $cnt -gt 8) { break }
        $bad = $false; $dig = ''
        for ($i = 0; $i -lt $cnt; $i++) {
            $id = [int][BitConverter]::ToUInt16($b, $q); if (-not $dsz.ContainsKey($id)) { $bad = $true; break }
            if ($id -eq 0x0B -or $dig -eq '') { $dig = Hex $b ($q + 2) 6 }
            $q += 2 + $dsz[$id]
        }
        if ($bad) { break }
        $es = [int][BitConverter]::ToUInt32($b, $q); $q += 4; $n++
        $key = '{0:X8}' -f $type; $tn = if ($names.ContainsKey($key)) { $names[$key] } else { $key }
        $types[$tn] = 1 + [int]$types[$tn]
        $txt = $null
        switch ($key) {
            '80000003' { $txt = 'size {0:X} | {1}' -f [BitConverter]::ToUInt64($b, $q + 8), (DevPath $b ($q + 32) ([int][BitConverter]::ToUInt64($b, $q + 24))) }
            '80000004' { $txt = 'size {0:X} | {1}' -f [BitConverter]::ToUInt64($b, $q + 8), (DevPath $b ($q + 32) ([int][BitConverter]::ToUInt64($b, $q + 24))); $drv += "PCR$pcr $txt" }
            '80000005' { $txt = 'size {0:X} | {1}' -f [BitConverter]::ToUInt64($b, $q + 8), (DevPath $b ($q + 32) ([int][BitConverter]::ToUInt64($b, $q + 24))); $drv += "PCR$pcr $txt" }
            '800000E0' { $nl = [int][BitConverter]::ToUInt64($b, $q + 16); $dl = [int][BitConverter]::ToUInt64($b, $q + 24); $txt = '{0} ({1} bytes) | {2}' -f [Text.Encoding]::Unicode.GetString($b, $q + 32, 2 * $nl), $dl, (CertNames $b ($q + 32 + 2 * $nl) $dl); $auth += $txt }
            '80000001' { $nl = [int][BitConverter]::ToUInt64($b, $q + 16); $dl = [int][BitConverter]::ToUInt64($b, $q + 24); $vn = [Text.Encoding]::Unicode.GetString($b, $q + 32, 2 * $nl); $val = if ($dl -le 4) { Hex $b ($q + 32 + 2 * $nl) $dl } else { "$dl bytes, digest $dig" }; $txt = "$vn = $val"; $vars += $txt }
            '80000008' { $txt = 'base {0:X} len {1:X} digest {2}' -f [BitConverter]::ToUInt64($b, $q), [BitConverter]::ToUInt64($b, $q + 8), $dig; $fw += $txt }
            '8000000A' { $dl = [int]$b[$q]; $txt = '{0} base {1:X} len {2:X} digest {3}' -f ([Text.Encoding]::ASCII.GetString($b, $q + 1, $dl) -replace '[^\x20-\x7E]', '.'), [BitConverter]::ToUInt64($b, $q + 1 + $dl), [BitConverter]::ToUInt64($b, $q + 9 + $dl), $dig; $fw += $txt }
            '00000008' { $crtm = (Hex $b $q ([Math]::Min($es, 16))) + ' digest ' + $dig; $txt = $crtm }
            '00000001' { $txt = ([Text.Encoding]::ASCII.GetString($b, $q, [Math]::Min($es, 60)) -replace '[^\x20-\x7E]', '.') + ' digest ' + $dig }
            '80000007' { $txt = [Text.Encoding]::ASCII.GetString($b, $q, [Math]::Min($es, 100)) -replace '[^\x20-\x7E]', '.' }
            '00000005' { $txt = [Text.Encoding]::ASCII.GetString($b, $q, [Math]::Min($es, 100)) -replace '[^\x20-\x7E]', '.' }
            '00000004' { $seps++ }
        }
        if ($Detail -and $key -ne '00000004' -and $key -ne '00000006' -and $key -ne '0000000C') { $lines += ('  PCR{0,-2} {1,-26} {2}' -f $pcr, $tn, $(if ($txt) { $txt } else { "$es bytes" })) }
        $o = $q + $es
    }
    $f = Get-Item $p
    '{0:MM-dd HH:mm:ss} {1} {2,6}b | fw {3} | crtm {4} | drivers {5} | authorities {6}' -f $f.LastWriteTime, $f.Name.Substring(6, 4), $b.Length, (($fw | ForEach-Object { ($_ -split 'digest ')[1] }) -join ','), ($crtm -split 'digest ')[1], $drv.Count, $auth.Count
    if ($Detail) { $lines; '  variables: ' + ($vars -join ' ; '); '  event types: ' + (($types.GetEnumerator() | Sort-Object Name | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join ', ') }
    else { foreach ($d in $drv) { "      driver: $d" }; foreach ($a in $auth) { "      authority: $a" } }
}
