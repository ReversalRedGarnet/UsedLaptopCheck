<#
.SYNOPSIS
    Used / refurbished laptop check for Windows 10 and 11 (v4.2).

.DESCRIPTION
    Read-only health check to run BEFORE you buy a second-hand laptop:
    identity, battery, drive health (SMART), company/owner locks, crash history,
    hardware present, disk-speed and CPU stress tests.
    Fully hands-off: the only interaction is the Windows admin prompt (UAC).
    Saves a text report next to the script. Installs nothing and changes no settings.

.PARAMETER Full
    Longer run: 90-second CPU stress test and the full SMART table.

.PARAMETER Yes
    No longer needed (the run never asks questions). Accepted so old commands still work.

.PARAMETER SkipSpeedTest
    Skip the disk-speed test (writes and deletes a 256 MB temp file).

.PARAMETER SkipStress
    Skip the CPU stress test (30 seconds, 90 with -Full).

.PARAMETER SkipManual
    No longer needed (the hands-on checklist is not in the terminal). Accepted so old commands still work.

.PARAMETER NoElevate
    Do not ask for Administrator rights. Some checks will be skipped.

.PARAMETER OutDir
    Folder for the report file. Default: the script's folder, else %TEMP%.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1 -Full
#>
[CmdletBinding()]
param(
    [switch]$Full,
    [switch]$Yes,
    [switch]$SkipSpeedTest,
    [switch]$SkipStress,
    [switch]$SkipManual,
    [switch]$NoElevate,
    [string]$OutDir,
    # Internal: set only by the script's own elevated relaunch, so that window waits for one key at the end.
    [Parameter(DontShow)][switch]$LaunchedElevated
)

$ScriptVersion = '4.2'
$ErrorActionPreference = 'SilentlyContinue'
# -Yes and -SkipManual are accepted for old instructions but do nothing: the run never asks questions.

# Exit code that tells Run-Check.bat "the elevated window has taken over, close the launcher".
$HandOffExitCode = 99

# ---------- 0. Administrator + report file ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $NoElevate) {
    Write-Host "Not running as Administrator - asking Windows to restart this script as Admin..." -ForegroundColor Yellow
    # No -NoExit: never leave an interactive Administrator shell open on someone else's laptop.
    # -LaunchedElevated makes the new window wait for one key at the end instead, then close.
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-LaunchedElevated')
    foreach ($k in $PSBoundParameters.Keys) {
        if ($k -eq 'LaunchedElevated') { continue }   # already added above
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) {
            if ($v.IsPresent) { $argList += "-$k" }
        } else {
            $argList += "-$k"
            $argList += "`"$v`""
        }
    }
    try {
        Start-Process -FilePath powershell.exe -Verb RunAs -ArgumentList $argList -ErrorAction Stop
        exit $HandOffExitCode
    } catch {
        Write-Host "Admin was declined. Continuing with LIMITED checks (no full SMART, event logs or BitLocker)." -ForegroundColor Yellow
        Write-Host ""
    }
}

$runTimer = [Diagnostics.Stopwatch]::StartNew()
try { $Host.UI.RawUI.WindowTitle = 'Used Laptop Check' } catch {}

$serialForName = ((Get-CimInstance Win32_BIOS).SerialNumber -replace '[^A-Za-z0-9]', '')
if (-not $serialForName) { $serialForName = 'unknown' }
$reportName = "report-$serialForName-$(Get-Date -Format 'yyyyMMdd-HHmm').txt"
$reportPath = $null
foreach ($dir in @($OutDir, $PSScriptRoot, $env:TEMP)) {
    if ($dir -and (Test-Path $dir)) {
        try {
            $p = Join-Path $dir $reportName
            Start-Transcript -Path $p -Force -ErrorAction Stop | Out-Null
            $reportPath = $p
            break
        } catch {}
    }
}

# ---------- helpers ----------
$script:cPass = 0; $script:cWarn = 0; $script:cFail = 0

function Say($label, $value, $status) {
    $color = 'White'
    switch ($status) {
        'PASS' { $color = 'Green';  $script:cPass++ }
        'WARN' { $color = 'Yellow'; $script:cWarn++ }
        'FAIL' { $color = 'Red';    $script:cFail++ }
        'INFO' { $color = 'Gray' }   # unknown / not judged: never moves the verdict
    }
    $tag = if ($status) { "[$status]" } else { "      " }
    Write-Host ("{0} {1,-26} {2}" -f $tag, $label, $value) -ForegroundColor $color
}
function Header($t) { Write-Host ""; Write-Host "=== $t ===" -ForegroundColor Cyan }
function Note($t)   { Write-Host "      $t" -ForegroundColor DarkGray }

function Test-OnBattery {
    # Most reliable: ask the battery driver whether mains power is connected.
    $bs = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus | Select-Object -First 1
    if ($bs -and $null -ne $bs.PowerOnline) { return (-not $bs.PowerOnline) }
    # Fallback: Win32_Battery status codes (1 = discharging, 4 = low, 5 = critical)
    $b = Get-CimInstance Win32_Battery | Select-Object -First 1
    if (-not $b) { return $false }
    return ($b.BatteryStatus -in 1, 4, 5)
}

# One stress-test sample: load, clock and temperature from a SINGLE Get-Counter call (about 1 s),
# so samples can be taken every 2 s. Falls back to CIM when a counter is missing
# (e.g. no thermal zone, or a non-English Windows with localized counter names).
$script:ctrOK = $true; $script:thermCtrOK = $true
function Get-StressSample {
    $r = @{ Load = $null; Clock = $null; Temp = $null }
    if ($script:ctrOK) {
        $paths = @('\Processor Information(_Total)\Processor Frequency',
                   '\Processor Information(_Total)\% Processor Performance',
                   '\Processor(_Total)\% Processor Time')
        if ($script:thermCtrOK) { $paths += '\Thermal Zone Information(*)\Temperature' }
        try {
            $s = (Get-Counter -Counter $paths -ErrorAction Stop).CounterSamples
            $base = ($s | Where-Object { $_.Path -like '*\processor frequency' }).CookedValue
            $perf = ($s | Where-Object { $_.Path -like '*\% processor performance' }).CookedValue
            $load = ($s | Where-Object { $_.Path -like '*\% processor time' }).CookedValue
            if ($base -and $perf) { $r.Clock = [math]::Round($base * $perf / 100) }
            if ($null -ne $load)  { $r.Load = [math]::Round($load) }
            if ($script:thermCtrOK) {
                $k = ($s | Where-Object { $_.Path -like '*\temperature' } | Measure-Object CookedValue -Maximum).Maximum
                if ($k -gt 200) { $r.Temp = [math]::Round($k - 273.15) } else { $script:thermCtrOK = $false }
            }
        } catch {
            # Drop the thermal counter first; if it was already dropped, stop using counters at all.
            if ($script:thermCtrOK) { $script:thermCtrOK = $false } else { $script:ctrOK = $false }
        }
    }
    if ($null -eq $r.Load)  { $r.Load  = (Get-CimInstance Win32_Processor | Select-Object -First 1).LoadPercentage }
    if ($null -eq $r.Clock) { $r.Clock = (Get-CimInstance Win32_Processor | Select-Object -First 1).CurrentClockSpeed }
    if ($null -eq $r.Temp -and -not $script:thermCtrOK) {
        try {
            $tz = Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop | Select-Object -First 1
            if ($tz) { $r.Temp = [math]::Round(($tz.CurrentTemperature / 10) - 273.15) }
        } catch {}
    }
    return $r
}

function Format-Elapsed($ts) { return ('{0}:{1:00}' -f [int][math]::Floor($ts.TotalMinutes), $ts.Seconds) }

Write-Host "USED LAPTOP CHECK v$ScriptVersion  -  $(Get-Date -Format 'yyyy-MM-dd HH:mm')  -  Admin: $isAdmin" -ForegroundColor Cyan
if ($reportPath) { Note "Report will be saved to: $reportPath" }
if (-not $isAdmin) { Note "Not Administrator: SMART, event logs, BitLocker and TPM details may be missing." }

# ---------- 1. Identity ----------
Header "1. IDENTITY (compare with the ad and the sticker on the bottom)"
$cs   = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
$cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
$os   = Get-CimInstance Win32_OperatingSystem
Say "Make/Model"    "$($cs.Manufacturer) $($cs.Model)"
Say "Serial number" $bios.SerialNumber
Say "BIOS"          "$($bios.SMBIOSBIOSVersion)  dated $(if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') } else { 'unknown' })  (rough age of the machine)"
Say "CPU"           "$($cpu.Name.Trim())  ($($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads)"
$ram   = @(Get-CimInstance Win32_PhysicalMemory)
$ramGB = [math]::Round(($ram | Measure-Object Capacity -Sum).Sum / 1GB)
$slots = (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object MemoryDevices -Sum).Sum
Say "RAM" "$ramGB GB in $($ram.Count) of $slots slot(s), $($ram[0].Speed) MHz"
Get-CimInstance Win32_VideoController | ForEach-Object {
    Say "Graphics" "$($_.Name)  $($_.CurrentHorizontalResolution)x$($_.CurrentVerticalResolution) @ $($_.CurrentRefreshRate) Hz"
}
Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID | ForEach-Object {
    # EDID strings arrive as zero-padded byte arrays; built-in panels often report no friendly name.
    # Filter with -gt 0, not -ne 0: a $null array pipes one $null, which would become a NUL character.
    $n    = (-join ($_.UserFriendlyName | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ })).Trim()
    $mfr  = (-join ($_.ManufacturerName | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ })).Trim()
    $prod = (-join ($_.ProductCodeID    | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ })).Trim()
    $shown = if ($n) { $n } elseif ($mfr -or $prod) { "$mfr $prod (maker/product code, no name reported)".Trim() } else { 'Built-in panel (no name reported)' }
    Say "Screen" $shown
}
Say "Windows" "$($os.Caption) build $($os.BuildNumber), installed $($os.InstallDate.ToString('yyyy-MM-dd'))"
if ($os.Caption -match 'Enterprise') { Say "Edition note" "Enterprise edition = often an ex-company laptop (check locks below)" "WARN" }
Note "System clock reads: $(Get-Date -Format 'yyyy-MM-dd HH:mm') (a wrong clock can mean a weak CMOS battery or an unset display unit)"

# ---------- 2. Activation ----------
Header "2. WINDOWS ACTIVATION"
$lic = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationId='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" | Select-Object -First 1
if ($lic.LicenseStatus -eq 1) { Say "Activation" "Activated" "PASS" } else { Say "Activation" "NOT activated (status $($lic.LicenseStatus))" "WARN" }

# ---------- 3. Battery ----------
Header "3. BATTERY"
# NOTE: PowerShell variable names are case-insensitive. Never reuse a parameter name ($full would
# overwrite the -Full switch and silently fail to convert): battery variables use a $bat prefix.
$batDesign = 0; $batFull = 0; $cycles = $null; $capSource = $null
$xml = Join-Path $env:TEMP "battery-check.xml"
try {
    powercfg /batteryreport /output $xml /xml | Out-Null
    if (Test-Path -LiteralPath $xml) {
        $raw = Get-Content -LiteralPath $xml -Raw
        $m = [regex]::Match($raw, '<DesignCapacity>(\d+)</DesignCapacity>');         if ($m.Success) { $batDesign = [long]$m.Groups[1].Value }
        $m = [regex]::Match($raw, '<FullChargeCapacity>(\d+)</FullChargeCapacity>'); if ($m.Success) { $batFull   = [long]$m.Groups[1].Value }
        $m = [regex]::Match($raw, '<CycleCount>(\d+)</CycleCount>');                 if ($m.Success) { $cycles    = $m.Groups[1].Value }
        if ($batDesign -gt 0 -and $batFull -gt 0) { $capSource = 'powercfg' }
    }
} catch {} finally {
    if (Test-Path -LiteralPath $xml) { Remove-Item -LiteralPath $xml -Force }
}
# Fallback: the battery driver's own numbers (BatteryStaticData may need Administrator).
$bsd = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData | Select-Object -First 1
if (-not $capSource) {
    $fcc = Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity | Select-Object -First 1
    if ($batFull   -le 0 -and $fcc.FullChargedCapacity -gt 0) { $batFull   = [long]$fcc.FullChargedCapacity }
    if ($batDesign -le 0 -and $bsd.DesignedCapacity    -gt 0) { $batDesign = [long]$bsd.DesignedCapacity }
    if ($batDesign -gt 0 -and $batFull -gt 0) { $capSource = 'battery driver (root\wmi)' }
}
if (-not $cycles) {
    $cc = Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount | Select-Object -First 1
    if ($cc) { $cycles = [string]$cc.CycleCount }
}
$batPresent = [bool](Get-CimInstance Win32_Battery) -or [bool]$bsd -or $batDesign -gt 0 -or $batFull -gt 0
if ($capSource) {
    $pct = [math]::Round(100 * $batFull / $batDesign)
    if ($pct -gt 100) { $pct = 100 }
    Say "Design capacity" "$batDesign mWh"
    Say "Full charge now" "$batFull mWh  (source: $capSource)"
    $st = if ($pct -ge 80) { 'PASS' } elseif ($pct -ge 60) { 'WARN' } else { 'FAIL' }
    Say "Battery health" "$pct %  (80+ good, 60-80 fair, <60 replace)" $st
    if ($cycles) { Say "Cycle count" $cycles $(if ([int]$cycles -lt 500) { 'PASS' } else { 'WARN' }) }
} elseif ($batPresent) {
    Say "Battery" "Battery capacity unreadable on this laptop" "INFO"
    if ($cycles) { Say "Cycle count" $cycles $(if ([int]$cycles -lt 500) { 'PASS' } else { 'WARN' }) }
} else {
    Say "Battery" "No battery detected (missing, dead or a desktop)" "FAIL"
}
if ($bsd) { Say "Battery model" "$($bsd.ManufactureName) $($bsd.DeviceName)" }
$b = Get-CimInstance Win32_Battery | Select-Object -First 1
if ($b) { Say "Charge now" "$($b.EstimatedChargeRemaining) %  ($(if (Test-OnBattery) { 'on battery' } else { 'on AC power' }))" }

# ---------- 4. Storage ----------
Header "4. STORAGE"
Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' } | ForEach-Object {
    Say "Drive" "$($_.FriendlyName)  $([math]::Round($_.Size/1GB)) GB  $($_.MediaType)  $($_.BusType)"
    Say "Windows health" $_.HealthStatus $(if ($_.HealthStatus -eq 'Healthy') { 'PASS' } else { 'FAIL' })
    if ($_.MediaType -eq 'HDD') { Say "Drive type" "Spinning hard drive (slower, more fragile)" "WARN" }
    $rc = $_ | Get-StorageReliabilityCounter
    if ($rc) {
        if ($null -ne $rc.PowerOnHours) { Say "Power-on hours" "$($rc.PowerOnHours) h  (~$([math]::Round($rc.PowerOnHours/24)) days)" }
        if ($null -ne $rc.Wear)         { Say "Wear used" "$($rc.Wear) %" $(if ($rc.Wear -lt 50) { 'PASS' } else { 'WARN' }) }
        if ($null -ne $rc.Temperature)  { Say "Drive temp" "$($rc.Temperature) C" $(if ($rc.Temperature -ge 70) { 'WARN' } else { 'PASS' }) }
        if ($rc.ReadErrorsTotal -gt 0 -or $rc.WriteErrorsTotal -gt 0) { Say "Drive errors" "read $($rc.ReadErrorsTotal) / write $($rc.WriteErrorsTotal)" "FAIL" }
    }
    if ($_.BusType -eq 'NVMe') { Note "NVMe drive: the numbers above come from Windows' reliability counters." }
}

# Full SMART table (SATA drives, needs Administrator) - the same data CrystalDiskInfo shows
Write-Host ""
Note $(if ($Full) { "SMART attributes (SATA drives):" } else { "SMART attributes (SATA drives) - only problems shown; use -Full for the whole table:" })
$smartDrives = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_ATAPISmartData)
if ($smartDrives.Count -eq 0) {
    Say "Full SMART" "Not available (NVMe drive, RAID mode, or not Administrator)" "WARN"
} else {
    $names = @{ 5='Reallocated sectors'; 9='Power-on hours'; 12='Power cycles'; 177='Wear leveling (life left)'; 187='Uncorrectable errors';
                194='Temperature'; 196='Reallocation events'; 197='Pending sectors'; 198='Offline uncorrectable'; 199='CRC errors';
                231='SSD life left'; 233='Media wearout' }
    $smartRead = 0; $smartBad = 0
    foreach ($sd in $smartDrives) {
        $d = $sd.VendorSpecific
        if (-not $d) { continue }
        for ($i = 2; $i -lt 362; $i += 12) {
            $id = [int]$d[$i]
            if ($id -eq 0 -or -not $names.ContainsKey($id)) { continue }
            $cur = [int]$d[$i + 3]
            [uint64]$rawv = 0
            for ($k = 5; $k -ge 0; $k--) { $rawv = $rawv * 256 + $d[$i + 5 + $k] }
            $status = $null; $shown = "$rawv"
            switch ($id) {
                5   { $status = if ($rawv -eq 0) { 'PASS' } elseif ($rawv -lt 100) { 'WARN' } else { 'FAIL' } }
                187 { $status = if ($rawv -eq 0) { 'PASS' } else { 'WARN' } }
                196 { $status = if ($rawv -eq 0) { 'PASS' } else { 'WARN' } }
                197 { $status = if ($rawv -eq 0) { 'PASS' } else { 'FAIL' } }
                198 { $status = if ($rawv -eq 0) { 'PASS' } else { 'FAIL' } }
                199 { $status = if ($rawv -eq 0) { 'PASS' } else { 'WARN' } }
                9   { $shown = "$rawv h (~$([math]::Round($rawv/24)) days)" }
                194 { $shown = "$($rawv -band 0xFF) C" }
                177 { $shown = "$cur % left (normalized)"; $status = if ($cur -ge 50) { 'PASS' } else { 'WARN' } }
                231 { $shown = "$cur % left (normalized)"; $status = if ($cur -ge 50) { 'PASS' } else { 'WARN' } }
                233 { $shown = "$cur % left (normalized)"; $status = if ($cur -ge 50) { 'PASS' } else { 'WARN' } }
            }
            $smartRead++
            if ($status -eq 'WARN' -or $status -eq 'FAIL') { $smartBad++ }
            if ($Full -or $status -eq 'WARN' -or $status -eq 'FAIL') { Say $names[$id] $shown $status }
        }
    }
    if (-not $Full -and $smartRead -gt 0 -and $smartBad -eq 0) { Say "SMART attributes" "$smartRead key attributes read, no problems" "PASS" }
    $pf = Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus
    if ($pf) {
        $bad = @($pf | Where-Object { $_.PredictFailure }).Count
        Say "Drive predicts failure" $(if ($bad -gt 0) { 'YES - the drive says it is failing' } else { 'No' }) $(if ($bad -gt 0) { 'FAIL' } else { 'PASS' })
    }
}
Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | ForEach-Object {
    Say "Volume $($_.DeviceID)" "$([math]::Round($_.FreeSpace/1GB)) GB free of $([math]::Round($_.Size/1GB)) GB"
}

# Disk speed test (write only - read speed right after writing is served from cache)
Write-Host ""
if ($SkipSpeedTest) {
    Note "Disk speed test skipped (-SkipSpeedTest)."
} else {
    Note "Disk speed test: writing and deleting a 256 MB temp file..."
    $f = Join-Path $env:TEMP 'disktest.bin'
    $fs = $null
    try {
        $buf = New-Object byte[] (4MB)
        (New-Object Random).NextBytes($buf)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fs = [IO.File]::Create($f)
        for ($n = 0; $n -lt 64; $n++) { $fs.Write($buf, 0, $buf.Length) }
        $fs.Flush($true); $fs.Close(); $fs = $null; $sw.Stop()
        $w = [math]::Round(256 / $sw.Elapsed.TotalSeconds)
        Say "Write speed" "$w MB/s  (healthy SATA SSD: 200+, NVMe: 500+)" $(if ($w -ge 150) { 'PASS' } elseif ($w -ge 60) { 'WARN' } else { 'FAIL' })
    } catch {
        Say "Speed test" "Could not run" "WARN"
    } finally {
        # Always remove the temp file, even if the write failed half-way.
        if ($fs) { try { $fs.Dispose() } catch {} }
        if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force }
    }
}

# ---------- 5. Locks ----------
Header "5. COMPANY / OWNER LOCKS (should all be 'No')"
$dsreg = dsregcmd /status 2>$null
$aad = ($dsreg | Select-String 'AzureAdJoined\s*:\s*(\w+)').Matches.Groups[1].Value
$dom = ($dsreg | Select-String 'DomainJoined\s*:\s*(\w+)').Matches.Groups[1].Value
$mdm = ($dsreg | Select-String 'MdmUrl\s*:\s*(\S+)').Matches.Groups[1].Value
Say "Azure AD joined" $aad $(if ($aad -eq 'YES') { 'FAIL' } else { 'PASS' })
Say "Domain joined" "$dom (PartOfDomain=$($cs.PartOfDomain))" $(if ($dom -eq 'YES' -or $cs.PartOfDomain) { 'FAIL' } else { 'PASS' })
Say "MDM enrolled" $(if ($mdm) { $mdm } else { 'No' }) $(if ($mdm) { 'FAIL' } else { 'PASS' })

$mgmtPat = 'TeamViewer|AnyDesk|Absolute|Computrace|Intune|CrowdStrike|Sophos|SentinelOne|ManageEngine|Kaseya|ConnectWise|ScreenConnect|Splashtop|LogMeIn|Citrix|Zscaler|Forcepoint|Carbon Black|Tanium'
$mgmt = @(Get-Service | Where-Object { $_.DisplayName -match $mgmtPat -or $_.Name -match $mgmtPat })
if ($mgmt.Count -gt 0) {
    Say "Management/remote sw" (($mgmt | Select-Object -First 4 | ForEach-Object { $_.DisplayName }) -join '; ') "WARN"
    Note "Company or remote-control software can lock or watch the laptop. Ask the seller to remove it."
} else { Say "Management/remote sw" "None found" "PASS" }

$bl = Get-BitLockerVolume -MountPoint $env:SystemDrive
if ($bl) {
    Say "BitLocker (C:)" "$($bl.ProtectionStatus)" $(if ($bl.ProtectionStatus -eq 'On') { 'WARN' } else { 'PASS' })
    if ($bl.ProtectionStatus -eq 'On') { Note "BitLocker ON: get the recovery key from the seller, or a reinstall can lock you out." }
} else { Say "BitLocker (C:)" "Not readable (needs Administrator, or not supported on this edition)" }

$tpm = Get-Tpm
if ($tpm) { Say "TPM" "Present: $($tpm.TpmPresent)  Ready: $($tpm.TpmReady)" $(if ($tpm.TpmPresent) { 'PASS' } else { 'WARN' }) }
$sb = $null; $uefi = $null
if ($isAdmin) {
    $uefi = $true
    try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop } catch { $uefi = $false }
}
if ($null -ne $sb) { Say "Secure Boot" $(if ($sb) { 'On' } else { 'Off' }) $(if ($sb) { 'PASS' } else { 'WARN' }) }
$users = @(Get-LocalUser | Where-Object { $_.Enabled } | ForEach-Object { $_.Name })
if ($users.Count -gt 0) { Say "Local accounts" ($users -join ', ') }
Note "(By hand: press F10 or F2 at boot - the BIOS must open with NO password prompt.)"

# ---------- 6. Stability history ----------
Header "6. STABILITY HISTORY (last 30 days of Windows logs)"
if (-not $isAdmin) {
    Say "Event logs" "Needs Administrator - skipped" "WARN"
} else {
    $since = (Get-Date).AddDays(-30)
    $kpEvents = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=41; StartTime=$since })
    $kpCrash  = @($kpEvents | Where-Object { $_.Properties[0].Value -ne 0 }).Count
    $kpPower  = $kpEvents.Count - $kpCrash
    $bsod = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WER-SystemErrorReporting'; Id=1001; StartTime=$since }).Count
    $dsk  = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='disk'; Id=7,11,51,153; StartTime=$since }).Count
    $whea = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$since }).Count
    Say "Power loss / forced off" "$kpPower" $(if ($kpPower -eq 0) { 'PASS' } else { 'WARN' })
    if ($kpPower -gt 0) { Note "Common on shop display units (switched off at closing, flat battery). Ask the seller." }
    Say "Crash restarts" "$kpCrash" $(if ($kpCrash -eq 0) { 'PASS' } else { 'FAIL' })
    Say "Blue screens (BSOD)" "$bsod" $(if ($bsod -eq 0) { 'PASS' } else { 'FAIL' })
    Say "Disk errors" "$dsk" $(if ($dsk -eq 0) { 'PASS' } else { 'FAIL' })
    Say "Hardware errors (WHEA)" "$whea" $(if ($whea -eq 0) { 'PASS' } else { 'FAIL' })
    Note "(A freshly reinstalled Windows will show 0 - that only means the log is new.)"
}

# ---------- 7. Hardware present ----------
Header "7. HARDWARE PRESENT"
$wifi = Get-NetAdapter | Where-Object {
    ($_.Name -like '*Wi-Fi*' -or $_.InterfaceDescription -match 'Wi-Fi|WiFi|802\.11|Wireless-AC|Wireless LAN|WLAN') -and
    $_.InterfaceDescription -notmatch 'LTE|WWAN|Mobile Broadband'
}
Say "Wi-Fi adapter" $(if ($wifi) { $wifi[0].InterfaceDescription } else { 'NOT FOUND' }) $(if ($wifi) { 'PASS' } else { 'FAIL' })
$bt = Get-PnpDevice -Class Bluetooth | Where-Object { $_.Status -eq 'OK' }
Say "Bluetooth" $(if ($bt) { 'Found' } else { 'Not found' }) $(if ($bt) { 'PASS' } else { 'WARN' })
$cam = Get-PnpDevice -Class Camera, Image | Where-Object { $_.Status -eq 'OK' }
Say "Webcam" $(if ($cam) { $cam[0].FriendlyName } else { 'Not found' }) $(if ($cam) { 'PASS' } else { 'WARN' })
$aud = @(Get-PnpDevice -Class AudioEndpoint | Where-Object { $_.Status -eq 'OK' })
Say "Audio devices" "$($aud.Count) found" $(if ($aud.Count -gt 0) { 'PASS' } else { 'WARN' })
$fp = Get-PnpDevice | Where-Object { $_.FriendlyName -match 'fingerprint' -and $_.Status -eq 'OK' }
if ($fp) { Say "Fingerprint reader" $fp[0].FriendlyName "PASS" }
$badDev = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -ne 0 })
Say "Devices with errors" "$($badDev.Count)  (usually just missing drivers or a pending restart)" $(if ($badDev.Count -eq 0) { 'PASS' } else { 'WARN' })
$badDev | ForEach-Object { Write-Host "        - $($_.Name)  (error code $($_.ConfigManagerErrorCode))" -ForegroundColor Yellow }

# ---------- 7b. Windows 11 readiness (only on Windows 10) ----------
if ([int]$os.BuildNumber -lt 22000) {
    Header "7b. WINDOWS 11 READINESS (this PC runs Windows 10)"
    $t2 = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm
    $spec = if ($t2) { [string]$t2.SpecVersion } else { '' }
    if ($spec -match '^2\.0') { Say "TPM 2.0" "Present ($spec)" "PASS" }
    else { Say "TPM 2.0" "Not found - check the BIOS for TPM / Intel PTT / AMD fTPM and switch it on" "WARN" }
    if ($null -eq $uefi) { Say "UEFI + Secure Boot" "Run as Administrator to check" "WARN" }
    elseif (-not $uefi) { Say "UEFI + Secure Boot" "Legacy BIOS mode - Windows 11 needs UEFI" "WARN" }
    else { Say "UEFI + Secure Boot" "UEFI (Secure Boot is $(if ($sb) { 'on' } else { 'off, can be enabled' }))" "PASS" }
    Say "RAM (needs 4 GB+)" "$ramGB GB" $(if ($ramGB -ge 4) { 'PASS' } else { 'FAIL' })
    $diskGB = [math]::Round(((Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' } | Measure-Object Size -Maximum).Maximum) / 1GB)
    Say "Storage (needs 64 GB+)" "$diskGB GB" $(if ($diskGB -ge 64) { 'PASS' } else { 'FAIL' })
    Say "CPU" "$($cpu.Name.Trim())"
    Note "Windows 11 needs Intel 8th gen / AMD Ryzen 2000 or newer. Check Microsoft's supported-CPU list."
}

# ---------- 8. CPU stress test ----------
$stressSec = if ($Full) { 90 } else { 30 }
Header "8. CPU STRESS TEST ($stressSec seconds - best with the charger PLUGGED IN)"
if ($SkipStress) {
    Note "Skipped (-SkipStress)."
} else {
    $pool = $null; $workers = @(); $sync = $null; $clocks = @(); $maxT = 0; $onBattStart = $false
    try {
        $onBattStart = Test-OnBattery
        if ($onBattStart) { Say "Power source" "On battery - running anyway; the clock result will not be judged" "INFO" }

        # One runspace per logical CPU, all inside this process. The pool is opened BEFORE the timer
        # starts, so start-up cost does not skew the first clock samples (Start-Job spawned a
        # powershell.exe per thread). Each worker also has its own deadline in case cleanup fails.
        # The work is SHA-256 over an in-memory buffer: one .NET call loops natively, so threads do
        # not stall each other on garbage collection the way a PowerShell math loop does
        # (measured: ~100% load vs ~75-85% for a [math]::Sqrt loop). Nothing is written to disk.
        $threads = [int]$cpu.NumberOfLogicalProcessors
        if ($threads -lt 1) { $threads = [Environment]::ProcessorCount }
        $sync = [hashtable]::Synchronized(@{ Stop = $false })
        $burn = {
            param($sync, $maxSeconds)
            $end = [DateTime]::UtcNow.AddSeconds($maxSeconds)
            $h = [Security.Cryptography.SHA256]::Create()
            $buf = New-Object byte[] (1MB)
            try {
                while (-not $sync.Stop -and [DateTime]::UtcNow -lt $end) { [void]$h.ComputeHash($buf) }
            } finally { $h.Dispose() }
        }
        $pool = [RunspaceFactory]::CreateRunspacePool($threads, $threads)
        $pool.Open()
        for ($n = 0; $n -lt $threads; $n++) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($burn).AddArgument($sync).AddArgument($stressSec + 15)
            $workers += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
        }
        Note "Loading all $threads threads. Sampling clock and temperature every 2 seconds..."

        $sw = [Diagnostics.Stopwatch]::StartNew()
        for ($next = 2; $next -le $stressSec; $next += 2) {
            $wait = $next - $sw.Elapsed.TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
            elseif ($wait -lt -2) { continue }   # running late: skip this slot instead of bunching samples
            $smp = Get-StressSample
            if ($smp.Clock) { $clocks += $smp.Clock }
            if ($smp.Temp -gt $maxT) { $maxT = $smp.Temp }
            Write-Host ("   {0,3}s  load {1,3}%  clock {2} MHz  temp {3}" -f $next, $smp.Load, $smp.Clock, $(if ($smp.Temp) { "$($smp.Temp) C" } else { 'n/a' }))
        }
    } catch {
        Say "Stress test" "Could not run ($($_.Exception.Message))" "INFO"
    } finally {
        if ($sync) { $sync.Stop = $true }
        foreach ($w in $workers) { try { $w.PS.Stop() } catch {}; try { $w.PS.Dispose() } catch {} }
        if ($pool) { try { $pool.Close(); $pool.Dispose() } catch {} }
    }

    if ($clocks.Count -gt 0) {
        $onBatt = $onBattStart -or (Test-OnBattery)
        $first = ($clocks | Select-Object -First 3 | Measure-Object -Average).Average
        $last  = ($clocks | Select-Object -Last 3  | Measure-Object -Average).Average
        if ($first -and $last) {
            $clkText = "$([math]::Round($first)) -> $([math]::Round($last)) MHz"
            if ($onBatt) { Say "Clock start -> end" "$clkText  (on battery, not judged)" "INFO" }
            else { Say "Clock start -> end" $clkText $(if ($last -lt ($first * 0.6)) { 'WARN' } else { 'PASS' }) }
        }
        if ($maxT -gt 0) { Say "Peak temp" "$maxT C" $(if ($maxT -ge 95) { 'FAIL' } elseif ($maxT -ge 85) { 'WARN' } else { 'PASS' }) }
        else { Say "Peak temp" "Not readable on this laptop - feel the chassis, listen to the fan" "WARN" }
        Note "Did it freeze, restart, or sound like grinding? That is a FAIL."
    }
}

# ---------- 9. Hands-on checklist ----------
# TODO: the hands-on checklist (keyboard, screen, trackpad, ports, speakers, webcam, fingerprint,
# hinges, case, fan, charger, BIOS password) moves to the HTML report, with links to tools\*.html.

# ---------- Summary ----------
Header "SUMMARY"
Write-Host ("   PASS: {0}    WARN: {1}    FAIL: {2}" -f $script:cPass, $script:cWarn, $script:cFail) -ForegroundColor White
if ($script:cFail -gt 0) {
    Write-Host "   RED FLAGS found - scroll up for the [FAIL] lines. Do not buy until they are explained." -ForegroundColor Red
} elseif ($script:cWarn -gt 0) {
    Write-Host "   No hard failures. Check the [WARN] lines - use them to negotiate the price." -ForegroundColor Yellow
} else {
    Write-Host "   All checks passed." -ForegroundColor Green
}
Write-Host "   Still check by hand: keyboard, screen, trackpad, ports, speakers, hinges, fan, charger and the BIOS password." -ForegroundColor Cyan
Write-Host "   Before paying: get a receipt with the serial number, and the warranty in writing." -ForegroundColor Cyan
$runTimer.Stop()
Write-Host "   Total time: $(Format-Elapsed $runTimer.Elapsed)" -ForegroundColor DarkGray
if ($reportPath) {
    Write-Host "   Full report saved: $reportPath" -ForegroundColor DarkGray
    Write-Host "   (It contains the laptop's serial number - share it carefully.)" -ForegroundColor DarkGray
    Stop-Transcript | Out-Null
}
Write-Host ""
Write-Host "Check finished. Scroll up to read the results." -ForegroundColor Green
# Only the window this script opened for itself waits; in an existing terminal the prompt simply returns,
# and a non-elevated run from Run-Check.bat is kept open by the .bat.
if ($LaunchedElevated) {
    Write-Host "Press any key to close this window." -ForegroundColor Green
    try {
        # Throw away keys pressed during the run (e.g. while testing the keyboard), so the window does not close by accident.
        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
        [void][Console]::ReadKey($true)
    } catch {}
}
