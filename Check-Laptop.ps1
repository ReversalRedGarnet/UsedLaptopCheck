<#
.SYNOPSIS
    Used / refurbished laptop check for Windows 10 and 11 (v4.1).

.DESCRIPTION
    Read-only health check to run BEFORE you buy a second-hand laptop:
    identity, battery, drive health (full SMART), company/owner locks, crash history,
    hardware present, optional disk-speed and CPU stress tests, and a hands-on checklist.
    Saves a text report next to the script. Installs nothing and changes no settings.

.PARAMETER Yes
    Run the optional disk-speed and stress tests without asking.

.PARAMETER SkipSpeedTest
    Skip the disk-speed test (writes and deletes a 256 MB temp file).

.PARAMETER SkipStress
    Skip the 60-second CPU stress test.

.PARAMETER SkipManual
    Skip the interactive hands-on checklist (keyboard, screen, ports...).

.PARAMETER NoElevate
    Do not ask for Administrator rights. Some checks will be skipped.

.PARAMETER OutDir
    Folder for the report file. Default: the script's folder, else %TEMP%.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1 -Yes -SkipManual
#>
[CmdletBinding()]
param(
    [switch]$Yes,
    [switch]$SkipSpeedTest,
    [switch]$SkipStress,
    [switch]$SkipManual,
    [switch]$NoElevate,
    [string]$OutDir
)

$ScriptVersion = '4.1'
$ErrorActionPreference = 'SilentlyContinue'

# ---------- 0. Administrator + report file ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $NoElevate) {
    Write-Host "Not running as Administrator - asking Windows to restart this script as Admin..." -ForegroundColor Yellow
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    foreach ($k in $PSBoundParameters.Keys) {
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
        exit
    } catch {
        Write-Host "Admin was declined. Continuing with LIMITED checks (no full SMART, event logs or BitLocker)." -ForegroundColor Yellow
        Write-Host ""
    }
}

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
    }
    $tag = if ($status) { "[$status]" } else { "      " }
    Write-Host ("{0} {1,-26} {2}" -f $tag, $label, $value) -ForegroundColor $color
}
function Header($t) { Write-Host ""; Write-Host "=== $t ===" -ForegroundColor Cyan }
function Note($t)   { Write-Host "      $t" -ForegroundColor DarkGray }

function Ask-YN($prompt) {
    if ($Yes) { Write-Host "$prompt (auto: yes)" -ForegroundColor DarkGray; return $true }
    $a = Read-Host "$prompt (y/n)"
    return ($a -match '^(y|yes)$')
}

function Test-OnBattery {
    # Most reliable: ask the battery driver whether mains power is connected.
    $bs = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus | Select-Object -First 1
    if ($bs -and $null -ne $bs.PowerOnline) { return (-not $bs.PowerOnline) }
    # Fallback: Win32_Battery status codes (1 = discharging, 4 = low, 5 = critical)
    $b = Get-CimInstance Win32_Battery | Select-Object -First 1
    if (-not $b) { return $false }
    return ($b.BatteryStatus -in 1, 4, 5)
}

function Open-Tool($file) {
    $p = $null
    if ($PSScriptRoot) { $p = Join-Path $PSScriptRoot "tools\$file" }
    if ($p -and (Test-Path $p)) { Start-Process $p }
    else { Note "(tools\$file not found next to the script - skipped. Keep the whole folder together, including 'tools'.)" }
}

function Get-TempC {
    try {
        $c = Get-Counter '\Thermal Zone Information(*)\Temperature' -ErrorAction Stop
        $k = ($c.CounterSamples | Measure-Object CookedValue -Maximum).Maximum
        if ($k -gt 200) { return [math]::Round($k - 273.15) }
    } catch {}
    try {
        $tz = Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop | Select-Object -First 1
        if ($tz) { return [math]::Round(($tz.CurrentTemperature / 10) - 273.15) }
    } catch {}
    return $null
}
function Get-ClockMHz {
    try {
        $s = (Get-Counter '\Processor Information(_Total)\Processor Frequency', '\Processor Information(_Total)\% Processor Performance' -ErrorAction Stop).CounterSamples
        $base = ($s | Where-Object { $_.Path -like '*processor frequency' }).CookedValue
        $perf = ($s | Where-Object { $_.Path -like '*% processor performance' }).CookedValue
        if ($base -and $perf) { return [math]::Round($base * $perf / 100) }
    } catch {}
    return (Get-CimInstance Win32_Processor | Select-Object -First 1).CurrentClockSpeed
}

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
    $n = -join ($_.UserFriendlyName | Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ })
    Say "Screen" $(if ($n) { $n } else { 'unnamed panel' })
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
$design = 0; $full = 0; $cycles = $null
$xml = Join-Path $env:TEMP "battery-check.xml"
powercfg /batteryreport /output $xml /xml | Out-Null
if (Test-Path $xml) {
    $raw    = Get-Content $xml -Raw
    $design = [int]([regex]::Match($raw, '<DesignCapacity>(\d+)</DesignCapacity>').Groups[1].Value)
    $full   = [int]([regex]::Match($raw, '<FullChargeCapacity>(\d+)</FullChargeCapacity>').Groups[1].Value)
    $cycles = [regex]::Match($raw, '<CycleCount>(\d+)</CycleCount>').Groups[1].Value
    Remove-Item $xml -Force
}
if (-not $cycles) {
    $cc = Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount | Select-Object -First 1
    if ($cc) { $cycles = [string]$cc.CycleCount }
}
if ($design -gt 0) {
    $pct = [math]::Round(100 * $full / $design)
    if ($pct -gt 100) { $pct = 100 }
    Say "Design capacity" "$design mWh"
    Say "Full charge now" "$full mWh"
    $st = if ($pct -ge 80) { 'PASS' } elseif ($pct -ge 60) { 'WARN' } else { 'FAIL' }
    Say "Battery health" "$pct %  (80+ good, 60-80 fair, <60 replace)" $st
    if ($cycles) { Say "Cycle count" $cycles $(if ([int]$cycles -lt 500) { 'PASS' } else { 'WARN' }) }
} elseif (Get-CimInstance Win32_Battery) {
    Say "Battery" "Detected, but capacity data is unreadable" "WARN"
} else {
    Say "Battery" "No battery detected (missing, dead or a desktop)" "FAIL"
}
$bsd = Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData | Select-Object -First 1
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
Note "SMART attributes (SATA drives):"
$smartDrives = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_ATAPISmartData)
if ($smartDrives.Count -eq 0) {
    Say "Full SMART" "Not available (NVMe drive, RAID mode, or not Administrator)" "WARN"
} else {
    $names = @{ 5='Reallocated sectors'; 9='Power-on hours'; 12='Power cycles'; 177='Wear leveling (life left)'; 187='Uncorrectable errors';
                194='Temperature'; 196='Reallocation events'; 197='Pending sectors'; 198='Offline uncorrectable'; 199='CRC errors';
                231='SSD life left'; 233='Media wearout' }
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
            Say $names[$id] $shown $status
        }
    }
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
if (-not $SkipSpeedTest -and (Ask-YN "Run a quick disk speed test (writes and deletes a 256 MB temp file)?")) {
    $f = Join-Path $env:TEMP 'disktest.bin'
    $buf = New-Object byte[] (4MB)
    (New-Object Random).NextBytes($buf)
    try {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fs = [IO.File]::Create($f)
        1..64 | ForEach-Object { $fs.Write($buf, 0, $buf.Length) }
        $fs.Flush($true); $fs.Close(); $sw.Stop()
        $w = [math]::Round(256 / $sw.Elapsed.TotalSeconds)
        Say "Write speed" "$w MB/s  (healthy SATA SSD: 200+, NVMe: 500+)" $(if ($w -ge 150) { 'PASS' } elseif ($w -ge 60) { 'WARN' } else { 'FAIL' })
    } catch { Say "Speed test" "Could not run" "WARN" }
    Remove-Item $f -Force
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
Header "8. CPU STRESS TEST (60 seconds - laptop must be PLUGGED IN)"
if (-not $SkipStress) {
    $run = Ask-YN "Run the 60-second CPU stress test? (plug in the charger first)"
    if ($run -and (Test-OnBattery)) {
        if ($Yes) {
            Say "Power source" "On battery - results will be unreliable" "WARN"
        } else {
            for ($try = 0; $try -lt 3 -and (Test-OnBattery); $try++) {
                Read-Host "The laptop is on BATTERY. Plug in the charger, then press Enter" | Out-Null
            }
            if (Test-OnBattery) { Say "Power source" "Still on battery - results will be unreliable" "WARN" }
        }
    }
    if ($run) {
        $threads = $cpu.NumberOfLogicalProcessors
        $jobs = @()
        $clocks = @(); $maxT = 0
        try {
            $jobs = 1..$threads | ForEach-Object {
                Start-Job -ScriptBlock { $end = (Get-Date).AddSeconds(66); while ((Get-Date) -lt $end) { [math]::Sqrt(12345.678) | Out-Null } }
            }
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($sw.Elapsed.TotalSeconds -lt 60) {
                Start-Sleep -Seconds 4
                $load = (Get-CimInstance Win32_Processor | Select-Object -First 1).LoadPercentage
                $clk  = Get-ClockMHz
                $t    = Get-TempC
                $clocks += $clk
                if ($t -gt $maxT) { $maxT = $t }
                $elapsed = [int]$sw.Elapsed.TotalSeconds
                Write-Host ("   {0,3}s  load {1,3}%  clock {2} MHz  temp {3}" -f $elapsed, $load, $clk, $(if ($t) { "$t C" } else { 'n/a' }))
            }
        } finally {
            if ($jobs) { $jobs | Stop-Job; $jobs | Remove-Job -Force }
        }
        $first = ($clocks | Select-Object -First 3 | Measure-Object -Average).Average
        $last  = ($clocks | Select-Object -Last 3  | Measure-Object -Average).Average
        if ($first -and $last) {
            Say "Clock start -> end" "$([math]::Round($first)) -> $([math]::Round($last)) MHz" $(if ($last -lt ($first * 0.6)) { 'WARN' } else { 'PASS' })
        }
        if ($maxT -gt 0) { Say "Peak temp" "$maxT C" $(if ($maxT -ge 95) { 'FAIL' } elseif ($maxT -ge 85) { 'WARN' } else { 'PASS' }) }
        else { Say "Peak temp" "Not readable on this laptop - feel the chassis, listen to the fan" "WARN" }
        Note "Did it freeze, restart, or sound like grinding? That is a FAIL."
    }
} else { Note "Skipped (-SkipStress)." }

# ---------- 9. Hands-on checklist ----------
if (-not $SkipManual) {
    Header "9. HANDS-ON CHECKLIST  (y = works, n = problem, s = skip / not fitted)"
    $items = @(
        @{ N = 'Keyboard';          Q = 'Keyboard: every key types (and the backlight works)';     Tool = 'keyboard-test.html'; Tip = 'Opening the keyboard test page...' },
        @{ N = 'Screen';            Q = 'Screen: no dead pixels, stains or uneven backlight';      Tool = 'screen-test.html';   Tip = 'Opening the screen test page (press Start, then click through the colours)...' },
        @{ N = 'Trackpad / buttons'; Q = 'Trackpad and both buttons work (and touchscreen, if any)' },
        @{ N = 'Ports';             Q = 'Every USB / HDMI / audio port works' },
        @{ N = 'Speakers / mic';    Q = 'Speakers and microphone work' },
        @{ N = 'Webcam picture';    Q = 'Webcam shows a picture' },
        @{ N = 'Fingerprint reader'; Q = 'Fingerprint reader works (if fitted)' },
        @{ N = 'Hinges / lid';      Q = 'Hinges are firm: no creaking, cracks or wobble; lid closes flat' },
        @{ N = 'Case condition';    Q = 'Case is straight: no cracks, bulging bottom (swollen battery), missing screws' },
        @{ N = 'Fan noise';         Q = 'Fan runs and is not grinding or screaming' },
        @{ N = 'Charger / cable';   Q = 'Charger and cable are fine: plug fits snugly, battery charges' },
        @{ N = 'BIOS password';     Q = 'BIOS opens with NO password (press F10 or F2 at startup)' }
    )
    foreach ($it in $items) {
        Write-Host ""
        Write-Host "  $($it.Q)" -ForegroundColor White
        if ($it.Tool) {
            $o = Read-Host "  Open the test page? (y/n)"
            if ($o -match '^(y|yes)$') { Note $it.Tip; Open-Tool $it.Tool }
        }
        $a = Read-Host "  Result (y/n/s)"
        switch -Regex ($a) {
            '^(y|yes)$' { Say $it.N "OK" "PASS" }
            '^(n|no)$'  { Say $it.N "PROBLEM" "FAIL" }
            default     { Say $it.N "skipped" $null }
        }
    }
}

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
if ($SkipManual) { Write-Host "   Hands-on checks were skipped: do keyboard, screen, ports, speakers, hinges and the BIOS password by hand." -ForegroundColor Cyan }
Write-Host "   Before paying: get a receipt with the serial number, and the warranty in writing." -ForegroundColor Cyan
if ($reportPath) {
    Write-Host "   Full report saved: $reportPath" -ForegroundColor DarkGray
    Write-Host "   (It contains the laptop's serial number - share it carefully.)" -ForegroundColor DarkGray
    Stop-Transcript | Out-Null
}
Write-Host ""
if (-not $Yes) { Read-Host "Press Enter to close" | Out-Null }
