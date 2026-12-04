<#
.SYNOPSIS
    Writes three made-up results files (and their HTML reports) for trying the HTML report without
    running the whole check:
      test\sample-good.json      a laptop with no problems          -> Looks good
      test\sample-haggle.json    worn battery, hard disk, Windows 10 -> OK, use this to haggle
      test\sample-walkaway.json  Autopilot profile, pending sectors  -> Walk away
    The results are recorded with Check-Laptop.ps1's own functions (Say, Test-*, Get-Verdict,
    Save-Reports), so they have exactly the shape of a real report. Serial numbers are fake.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\test\make-samples.ps1
    powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1 -FromJson .\test\sample-haggle.json
#>
param([switch]$Open)   # -Open: also open the three reports in the browser

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'Check-Laptop.ps1'

# Load the function definitions and the lookup tables from the script, without running it.
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
$ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) | ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
$want = 'SevRank', 'KeyFactNames', 'SectionInfo', 'AskRelease', 'BuiltInEnrollmentProviders', 'IntelGenYear', 'RyzenSeriesYear', 'Win10EsuEnd', 'ScriptVersion'
$ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $want -contains $_.Left.VariablePath.UserPath } |
    ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
function New-HtmlReport { return $null }   # the HTML is built below with -FromJson, the real path
function Write-Host { }                    # keep the console quiet while recording

$OutDir = $PSScriptRoot
$Full = $false; $SkipSpeedTest = $false; $SkipStress = $false
$now = [datetime]'2026-12-04 10:30'

function Start-Sample([string]$Base, [bool]$Admin, [datetime]$When) {
    $script:Results = New-Object System.Collections.Generic.List[object]
    $script:Timings = [ordered]@{}
    $script:Section = 'Start'
    $script:SectionStartMs = 0
    $script:runTimer = [Diagnostics.Stopwatch]::StartNew()
    $script:runStarted = $When
    $script:isAdmin = $Admin
    $script:reportBase = $Base
}
function Save-Sample([int]$Seconds) {
    $script:runTimer.Stop()
    $v = Get-Verdict
    $paths = @(Save-Reports $v)
    # Save-Reports measures the run itself; give the sample a realistic run time instead.
    $j = [IO.File]::ReadAllText($paths[1], [Text.Encoding]::UTF8) -replace '"elapsedSeconds":\s*\d+', "`"elapsedSeconds`":  $Seconds"
    [IO.File]::WriteAllText($paths[1], $j, (New-Object System.Text.UTF8Encoding $false))
    Remove-Item -LiteralPath $paths[0]   # the .txt is not needed for the samples
    [pscustomobject]@{ Sample = $script:reportBase; Verdict = $v.Code; Issues = $v.AllIssues.Count; Ask = $v.AskSeller.Count + $v.AskMore.Count }
}
function L($desc, $ch) { [pscustomobject]@{ Description = $desc; ProductKeyChannel = $ch; GracePeriodRemaining = 0 } }
function M($loc, $ff, $type, $gb) { [pscustomobject]@{ DeviceLocator = $loc; FormFactor = $ff; SMBIOSMemoryType = $type; Capacity = [int64]$gb * 1GB } }
$builtin = @([pscustomobject]@{ ProviderID = 'Local Authority'; UPN = '' }, [pscustomobject]@{ ProviderID = 'Cloud Authority'; UPN = '' })
$askDrive = "Will you replace the drive before the sale?"

$summary = @()

# ------------------------------------------------------------------ 1. Looks good
Start-Sample 'sample-good' $true ([datetime]'2026-12-04 10:12')
Header 'x' 'Identity'
Say "Make/Model" "Dell Latitude 7420"
Say "Serial number" "DEMO7420GD" -Identifying
Say "BIOS" "1.31.0, last BIOS update 2025-11-02  (laptop from about 2021 or later, CPU launch year)"
Say "CPU" "11th Gen Intel(R) Core(TM) i5-1145G7 @ 2.60GHz  (4 cores / 8 threads)"
Say "RAM" "16 GB in 2 of 2 slot(s), 3200 MHz"
Test-RamSlots @((M 'DIMM A' 12 26 8), (M 'DIMM B' 12 26 8)) 2
Say "Graphics" "Intel(R) Iris(R) Xe Graphics  1920x1080 @ 60 Hz"
Say "Screen" "AUO 0F9D (maker/product code, no name reported)"
Say "Windows" "Microsoft Windows 11 Pro build 26100, first installed 2021-09-14, last major update 2025-10-20"
Header 'x' 'Activation'
Say "Activation" "Activated" 'PASS'
Test-LicenceChannel (L 'Windows(R) Operating System, OEM_DM channel' 'OEM:DM')
Header 'x' 'Battery'
Say "Design capacity" "63000 mWh"; Say "Full charge now" "57330 mWh  (source: powercfg)"
Say "Battery health" "91 %  (80+ good, 60-80 fair, <60 replace)" 'PASS'
Say "Cycle count" "212" 'PASS'
Say "Charge now" "72 %  (on AC power)"
Test-Charging ([pscustomobject]@{ HasBattery = $true; OnAC = $true; Charging = $true; Pct = 72; RateMw = 31000 })
Header 'x' 'Storage'
Say "Drive" "SAMSUNG MZVLB512HBJQ-000L7  477 GB  SSD  NVMe"
Say "Windows health" "Healthy" 'PASS'
Say "Power-on hours" "4120 h  (~172 days)"
Say "Wear used" "6 %" 'PASS'
Say "Drive temp" "38 C" 'PASS'
Say "SMART table" "Not available (NVMe drive, RAID mode, or not Administrator)" 'INFO' -Advice "Normal for NVMe drives: Windows' own wear and error numbers above are used instead."
Say "Drive predicts failure" "No" 'PASS'
Say "Volume C:" "301 GB free of 476 GB"
Say "Write speed" "1480 MB/s  (NVMe, best of 2; good is 300+)" 'PASS'
Header 'x' 'Locks'
Say "Azure AD joined" "NO" 'PASS'; Say "MDM enrolled" "No" 'PASS'; Say "Domain joined" "NO" 'PASS'
Test-Autopilot $true ([pscustomobject]@{ CloudAssignedTenantDomain = ''; CloudAssignedTenantId = '' })
Test-MdmEnrollments $builtin
Say "Management/remote sw" "None found" 'PASS'
Test-Absolute @() @() @()
Say "BitLocker (C:)" "Off" 'PASS'
Say "TPM" "Present: True  Ready: True" 'PASS'
Say "Secure Boot" "On" 'PASS'
Say "Local accounts" "Owner" -Identifying
Test-BiosPassword ([pscustomobject]@{ Readable = $true; Reason = ''; Set = @(); Key = 'F2' })
Header 'x' 'Stability'
Say "Age" (Get-AgeLine (Get-CpuInfo 'Intel(R) Core(TM) i5-1145G7') ([datetime]'2021-09-14') ([datetime]'2025-10-20') 4120 ([datetime]'2025-11-02') $now 1830 $false)
foreach ($n in 'Power loss / forced off', 'Crash restarts', 'Blue screens (BSOD)', 'Disk errors', 'Hardware errors (WHEA)') { Say $n "0" 'PASS' }
Header 'x' 'Hardware'
Say "Wi-Fi adapter" "Intel(R) Wi-Fi 6 AX201 160MHz" 'PASS'; Say "Bluetooth" "Found" 'PASS'; Say "Webcam" "Integrated Webcam" 'PASS'
Say "Audio devices" "3 found" 'PASS'; Say "Fingerprint reader" "Goodix fingerprint" 'PASS'; Say "Devices with errors" "0" 'PASS'
Header 'x' 'Stress test'
Say "Clock start -> end" "3020 -> 2810 MHz  (-7%)" 'PASS'
Say "Peak temp" "82 C" 'PASS'
$summary += Save-Sample 72

# ------------------------------------------------------------------ 2. OK, use this to haggle
Start-Sample 'sample-haggle' $false ([datetime]'2026-12-04 10:41')
Header 'x' 'Identity'
Say "Make/Model" "Lenovo ThinkPad T470"
Say "Serial number" "DEMOT470HG" -Identifying
Say "BIOS" "N1QET98W (1.73 ), last BIOS update 2024-03-11  (laptop from about 2016 or later, CPU launch year)"
Say "CPU" "Intel(R) Core(TM) i5-7300U CPU @ 2.60GHz  (2 cores / 4 threads)"
Say "RAM" "8 GB in 1 of 2 slot(s), 2133 MHz"
Test-RamSlots @(M 'ChannelA-DIMM0' 12 26 8) 2
Say "Graphics" "Intel(R) HD Graphics 620  1366x768 @ 60 Hz"
Say "Screen" "Built-in panel (no name reported)"
Say "Windows" "Microsoft Windows 10 Pro build 19045, first installed 2019-02-03, last major update 2023-06-14"
Header 'x' 'Activation'
Say "Activation" "Activated" 'PASS'
Test-LicenceChannel (L 'Windows(R) Operating System, OEM_DM channel' 'OEM:DM')
Header 'x' 'Battery'
Say "Design capacity" "24000 mWh"; Say "Full charge now" "13920 mWh  (source: powercfg)"
Say "Battery health" "58 %  (80+ good, 60-80 fair, <60 replace)" -Sev Major -Advice "Worn out: expect well under half the original runtime. Budget for a new battery." `
    -Ask "Has the battery been replaced? Will you replace it or lower the price?"
Say "Cycle count" "640" -Sev Minor -Advice "Many charge cycles: the battery will keep wearing faster from here."
Say "Charge now" "45 %  (on AC power)"
Test-Charging ([pscustomobject]@{ HasBattery = $true; OnAC = $true; Charging = $true; Pct = 45; RateMw = 18000 })
Header 'x' 'Storage'
Say "Drive" "ST500LM030-2E717D  466 GB  HDD  SATA"
Say "Drive type" "Spinning hard drive" -Sev Minor -Advice "Hard disks are slow and fragile compared with an SSD. Budget for an SSD upgrade."
Say "Windows health" "Healthy" 'PASS'
Say "Wear / power-on hours" "Not readable for this drive" 'INFO' -Advice "Needs Administrator."
Say "SMART table" "Not available (NVMe drive, RAID mode, or not Administrator)" 'INFO' -Advice "Normal for NVMe drives: Windows' own wear and error numbers above are used instead."
Say "Volume C:" "212 GB free of 465 GB"
Say "Write speed" "92 MB/s  (HDD, best of 1; good is 60+)" 'PASS'
Header 'x' 'Locks'
Say "Azure AD joined" "NO" 'PASS'; Say "MDM enrolled" "No" 'PASS'; Say "Domain joined" "NO" 'PASS'
Test-Autopilot $true ([pscustomobject]@{ CloudAssignedTenantDomain = ''; CloudAssignedTenantId = '' })
Test-MdmEnrollments $builtin
Say "Management/remote sw" "None found" 'PASS'
Test-Absolute @() @() @()
Say "BitLocker (C:)" "Not readable" 'INFO' -Advice "Needs Administrator."
Say "TPM" "Not readable" 'INFO' -Advice "Needs Administrator."
Say "Secure Boot" "Not readable" 'INFO' -Advice "Needs Administrator."
Say "Local accounts" "Sam" -Identifying
Test-BiosPassword ([pscustomobject]@{ Readable = $false; Reason = 'needs Administrator'; Set = @(); Key = 'F1' })
Header 'x' 'Stability'
Say "Age" (Get-AgeLine (Get-CpuInfo 'Intel(R) Core(TM) i5-7300U') ([datetime]'2019-02-03') ([datetime]'2023-06-14') 0 ([datetime]'2024-03-11') $now $null $false)
Say "Event logs" "Not checked" 'INFO' -Advice "Crash and error history needs Administrator. Run it again and approve the admin prompt."
Header 'x' 'Hardware'
Say "Wi-Fi adapter" "Intel(R) Dual Band Wireless-AC 8265" 'PASS'; Say "Bluetooth" "Found" 'PASS'; Say "Webcam" "Integrated Camera" 'PASS'
Say "Audio devices" "2 found" 'PASS'; Say "Devices with errors" "0" 'PASS'
Header 'x' 'Windows 11 readiness'
$cpu7 = Get-CpuInfo 'Intel(R) Core(TM) i5-7300U CPU @ 2.60GHz'
Say "Processor family" "$($cpu7.Label) (too old for Windows 11)"
Say "TPM" "Not readable without Administrator"
Say "Boot mode" "Not readable without Administrator"
Test-Windows10 $cpu7 '' $false $null 8 466 $now 'Microsoft Windows 10 Pro'
Header 'x' 'Stress test'
Say "Clock start -> end" "2690 -> 2360 MHz  (-12%)" 'PASS'
Say "Peak temp" "88 C" 'PASS' -KeepAdvice -Advice "Warm under load, which is normal for thin laptops."
$summary += Save-Sample 95

# ------------------------------------------------------------------ 3. Walk away
Start-Sample 'sample-walkaway' $true ([datetime]'2026-12-04 11:05')
Header 'x' 'Identity'
Say "Make/Model" "HP ProBook 450 G7"
Say "Serial number" "DEMO450WAY" -Identifying
Say "BIOS" "S71 Ver. 01.17.00, last BIOS update 2023-08-29  (laptop from about 2019 or later, CPU launch year)"
Say "CPU" "Intel(R) Core(TM) i5-10210U CPU @ 1.60GHz  (4 cores / 8 threads)"
Say "RAM" "8 GB in 1 of 2 slot(s), 2667 MHz"
Test-RamSlots @(M 'Bottom-Slot 1(left)' 12 26 8) 2
Say "Graphics" "Intel(R) UHD Graphics  1920x1080 @ 60 Hz"
Say "Screen" "Built-in panel (no name reported)"
Say "Windows" "Microsoft Windows 11 Pro build 26100, installed 2025-04-02"
Header 'x' 'Activation'
Say "Activation" "Activated" 'PASS'
Test-LicenceChannel (L 'Windows(R) Operating System, OEM_DM channel' 'OEM:DM')
Header 'x' 'Battery'
Say "Design capacity" "45000 mWh"; Say "Full charge now" "34200 mWh  (source: powercfg)"
Say "Battery health" "76 %  (80+ good, 60-80 fair, <60 replace)" -Sev Minor -Advice "Noticeably worn: shorter runtime than when new. Use it to haggle." `
    -Ask "Has the battery been replaced? Will you replace it or lower the price?"
Say "Cycle count" "310" 'PASS'
Say "Charge now" "100 %  (on AC power)"
Test-Charging ([pscustomobject]@{ HasBattery = $true; OnAC = $true; Charging = $false; Pct = 100; RateMw = 0 })
Header 'x' 'Storage'
Say "Drive" "TOSHIBA MQ04ABF100  932 GB  HDD  SATA"
Say "Drive type" "Spinning hard drive" -Sev Minor -Advice "Hard disks are slow and fragile compared with an SSD. Budget for an SSD upgrade."
Say "Windows health" "Healthy" 'PASS'
Say "Power-on hours" "15210 h  (~634 days)"
Say "Reallocated sectors" "24" -Sev Major -Advice "The drive has swapped out bad sectors: it is wearing out. Back up often and watch the number." -Ask "Has this drive had any problems or been replaced?"
Say "Power-on hours" "15210 h (~634 days)" -Quiet
Say "Power cycles" "2410" -Quiet
Say "Temperature" "41 C" -Quiet
Say "Reallocation events" "3" -Sev Major -Advice "The drive has swapped out bad sectors: it is wearing out. Back up often and watch the number." -Ask "Has this drive had any problems or been replaced?"
Say "Pending sectors" "16" -Sev DealBreaker -Advice "Sectors waiting to be remapped: the drive is actively failing." -Ask $askDrive
Say "Offline uncorrectable" "0" 'PASS'
Say "CRC errors" "0" 'PASS'
Say "Drive predicts failure" "No" 'PASS'
Say "Volume C:" "604 GB free of 931 GB"
Say "Write speed" "71 MB/s  (HDD, best of 1; good is 60+)" 'PASS'
Header 'x' 'Locks'
Say "Azure AD joined" "NO" 'PASS'; Say "MDM enrolled" "No" 'PASS'; Say "Domain joined" "NO" 'PASS'
Test-Autopilot $true ([pscustomobject]@{ CloudAssignedTenantDomain = 'contoso-demo.onmicrosoft.com'; CloudAssignedTenantId = '00000000-1111-2222-3333-444444444444' })
Test-MdmEnrollments $builtin
Say "Management/remote sw" "None found" 'PASS'
Test-Absolute @() @() @([pscustomobject]@{ Name = 'Absolute Persistence Module Current State'; Value = 'Inactive' })
Say "BitLocker (C:)" "Off" 'PASS'
Say "TPM" "Present: True  Ready: True" 'PASS'
Say "Secure Boot" "On" 'PASS'
Say "Local accounts" "Admin, kiosk" -Identifying
Test-BiosPassword ([pscustomobject]@{ Readable = $true; Reason = ''; Set = @('Setup Password'); Key = 'F10' })
Header 'x' 'Stability'
Say "Age" (Get-AgeLine (Get-CpuInfo 'Intel(R) Core(TM) i5-10210U') ([datetime]'2025-04-02') ([datetime]'2025-04-02') 15210 ([datetime]'2023-08-29') $now 2410 $false)
Say "Power loss / forced off" "4" -Sev Minor -Advice "Forced power-offs or power loss. Common on shop display units that are switched off at closing time." -Ask "Has it been switched off at the wall a lot, for example as a display unit?"
foreach ($n in 'Crash restarts', 'Blue screens (BSOD)') { Say $n "0" 'PASS' }
Say "Disk errors" "7" -Sev Major -Advice "Windows logged disk errors: the drive or its connection may be failing." -Ask "Has this drive had any problems or been replaced?"
Say "Hardware errors (WHEA)" "0" 'PASS'
Header 'x' 'Hardware'
Say "Wi-Fi adapter" "Realtek RTL8822CE 802.11ac PCIe Adapter" 'PASS'; Say "Bluetooth" "Found" 'PASS'; Say "Webcam" "HP HD Camera" 'PASS'
Say "Audio devices" "2 found" 'PASS'; Say "Devices with errors" "0" 'PASS'
Header 'x' 'Stress test'
Say "Clock start -> end" "2890 -> 2410 MHz  (-17%)" 'PASS'
Say "Peak temp" "91 C" 'PASS' -KeepAdvice -Advice "Warm under load, which is normal for thin laptops."
$summary += Save-Sample 118

Remove-Item Function:\Write-Host
$summary | Format-Table -AutoSize | Out-String | Write-Output

# Build each HTML report through the real -FromJson path.
foreach ($s in 'good', 'haggle', 'walkaway') {
    $args2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath, '-FromJson', (Join-Path $PSScriptRoot "sample-$s.json"))
    if (-not $Open) { $args2 += '-NoOpen' }
    & powershell.exe @args2
}
