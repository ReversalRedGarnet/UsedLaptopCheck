<#
.SYNOPSIS
    Used / refurbished laptop check for Windows 10 and 11 (v4.3).

.DESCRIPTION
    Read-only health check to run BEFORE you buy a second-hand laptop:
    identity, battery, drive health (SMART), company/owner locks, crash history,
    hardware present, disk-speed and CPU stress tests.
    Fully hands-off: the only interaction is the Windows admin prompt (UAC).
    Ends with a verdict (Walk away / Only if the seller fixes it / OK, use this to haggle / Looks good)
    and saves report-<serial>-<date>.txt (short summary) and .json (every result) next to the script.
    Installs nothing and changes no settings.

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
    Folder for the report files. Default: the script's folder, else %TEMP%.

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

$ScriptVersion = '4.3'
$ErrorActionPreference = 'SilentlyContinue'
# -Yes and -SkipManual are accepted for old instructions but do nothing: the run never asks questions.

# Exit code that tells Run-Check.bat "the elevated window has taken over, close the launcher".
$HandOffExitCode = 99

# ---------- 0. Administrator ----------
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
$runStarted = Get-Date
try { $Host.UI.RawUI.WindowTitle = 'Used Laptop Check' } catch {}

$serialForName = ((Get-CimInstance Win32_BIOS).SerialNumber -replace '[^A-Za-z0-9]', '')
if (-not $serialForName) { $serialForName = 'unknown' }
$reportBase = "report-$serialForName-$(Get-Date -Format 'yyyyMMdd-HHmm')"

# ---------- results model ----------
# Every check adds ONE object to $script:Results. The console lines, the verdict, the .txt summary
# and the .json (which the HTML report is built from) all come from this list.
#   Section, Name, Value
#   Status       PASS / WARN / FAIL / INFO   (INFO = a plain fact, or something that could not be checked)
#   Severity     DealBreaker / Major / Minor / None   (None for PASS and INFO)
#   Advice       one short sentence: what it means and what to do
#   AskSeller    optional question for the seller
#   SellerCanFix the seller can fix it before the sale (company lock, BitLocker, software...)
#   Kind         Fact (just information) or Check (something that was judged or tried)
#   Identifying  the value identifies the laptop or a previous owner (serial number, KMS server, account
#                and domain names). The HTML report's "Hide identifying details" toggle hides these.
$script:Results = New-Object System.Collections.Generic.List[object]
$script:Section = 'Start'
$SevRank = @{ DealBreaker = 3; Major = 2; Minor = 1; None = 0 }

function Header([string]$Title, [string]$Section) {
    $script:Section = if ($Section) { $Section } else { $Title }
    Write-Host ""; Write-Host "=== $Title ===" -ForegroundColor Cyan
}
function Note($t) { Write-Host "      $t" -ForegroundColor DarkGray }

# Say NAME VALUE                  -> a plain fact
# Say NAME VALUE PASS|INFO        -> a passed check, or one that could not be done (INFO never moves the verdict)
# Say NAME VALUE PASS -Sev Major  -> an issue: -Sev wins over the status. Minor = WARN, Major/DealBreaker = FAIL.
#   So a check can always pass its bad-case advice and severity; if -Sev is empty it is recorded as PASS.
#   -KeepAdvice keeps -Advice on a PASS as a note (e.g. "85-94 C is normal for thin laptops").
#   -Identifying marks values that identify the laptop or its previous owner.
function Say {
    param([string]$Name, $Value, [string]$Status, [string]$Sev, [string]$Advice, [string]$Ask, [switch]$SellerFix, [switch]$Quiet,
          [switch]$KeepAdvice, [switch]$Identifying)
    $kind = 'Check'
    if ($Sev -and $Sev -ne 'None') {
        $Status = if ($Sev -eq 'Minor') { 'WARN' } else { 'FAIL' }
    } else {
        $Sev = 'None'
        if (-not $Status) { $Status = 'INFO'; $kind = 'Fact' }
        if ($Status -eq 'PASS') {   # bad-case text does not apply
            if (-not $KeepAdvice) { $Advice = '' }
            $Ask = ''; $SellerFix = $false
        }
    }
    $valueText = ''
    if ($null -ne $Value) { $valueText = ([string]$Value).Trim() }
    $script:Results.Add([pscustomobject]@{
        Section      = $script:Section
        Name         = $Name
        Value        = $valueText
        Status       = $Status
        Severity     = $Sev
        Advice       = $Advice
        AskSeller    = $Ask
        SellerCanFix = [bool]$SellerFix
        Kind         = $kind
        Identifying  = [bool]$Identifying
    })
    if ($Quiet) { return }
    $color = switch ($Status) { 'PASS' { 'Green' } 'WARN' { 'Yellow' } 'FAIL' { 'Red' } default { if ($kind -eq 'Fact') { 'White' } else { 'Gray' } } }
    $tag = if ($kind -eq 'Fact') { '      ' } else { "[$Status]" }
    Write-Host ("{0} {1,-26} {2}" -f $tag, $Name, $Value) -ForegroundColor $color
    if ($Advice) { Note $Advice }
}

# Record that a whole section stopped early, so one failing call never stops the run.
# Note: inside try {}, an error such as indexing a null array stops the section (outside try,
# SilentlyContinue would skip just that line). Guard indexing and method calls on values that may be missing.
function SectionFailed($err) {
    Say "$($script:Section) (incomplete)" "Stopped early: $($err.Exception.Message)" 'INFO' -Advice "Part of this section could not be checked on this laptop."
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

# ---------- cleanup (also run by the outer finally, so Ctrl+C leaves nothing behind) ----------
# Every temp file is registered BEFORE it is created; the stress-test pool lives in script scope.
$script:TempFiles     = New-Object System.Collections.Generic.List[string]
$script:StressSync    = $null
$script:StressPool    = $null
$script:StressWorkers = @()

function Stop-StressTest {
    # Safe to call more than once. The flag stops each worker within one 1 MB hash (a few ms).
    if ($script:StressSync) { $script:StressSync.Stop = $true }
    foreach ($w in $script:StressWorkers) { try { $w.PS.Stop() } catch {}; try { $w.PS.Dispose() } catch {} }
    $script:StressWorkers = @()
    if ($script:StressPool) { try { $script:StressPool.Close(); $script:StressPool.Dispose() } catch {}; $script:StressPool = $null }
}
function Remove-TempFiles {
    foreach ($t in $script:TempFiles) { try { if (Test-Path -LiteralPath $t) { Remove-Item -LiteralPath $t -Force } } catch {} }
}

# ---------- verdict ----------
# Built from severities, not raw counts:
#   any DealBreaker                       -> Walk away
#   any Major the seller can fix          -> Only if the seller fixes it
#   any other Major / Minor issue         -> OK, use this to haggle
#   nothing                               -> Looks good
function Get-Verdict {
    $issues = @()
    for ($i = 0; $i -lt $script:Results.Count; $i++) {
        $r = $script:Results[$i]
        if ($r.Status -eq 'WARN' -or $r.Status -eq 'FAIL') { $issues += [pscustomobject]@{ R = $r; Rank = $SevRank[$r.Severity]; Idx = $i } }
    }
    $ranked = @($issues | Sort-Object @{ Expression = 'Rank'; Descending = $true }, @{ Expression = 'Idx'; Descending = $false } | ForEach-Object { $_.R })
    $dealBreakers = @($ranked | Where-Object { $_.Severity -eq 'DealBreaker' })
    $sellerFixes  = @($ranked | Where-Object { $_.Severity -eq 'Major' -and $_.SellerCanFix })
    $notChecked   = @($script:Results | Where-Object { $_.Status -eq 'INFO' -and $_.Kind -eq 'Check' })
    $nameList = { param($list) (($list | Select-Object -First 3 | ForEach-Object { $_.Name }) -join ', ') + $(if ($list.Count -gt 3) { ", +$($list.Count - 3) more" } else { '' }) }

    if ($dealBreakers.Count -gt 0) {
        $code = 'walk-away'; $title = 'Walk away'
        $reason = "Deal-breaker found: $(& $nameList $dealBreakers)."
    } elseif ($sellerFixes.Count -gt 0) {
        $code = 'seller-fix'; $title = 'Only if the seller fixes it'
        $reason = "Must be fixed before you pay: $(& $nameList $sellerFixes)."
    } elseif ($ranked.Count -gt 0) {
        $code = 'haggle'; $title = 'OK, use this to haggle'
        $reason = "No deal-breakers. $($ranked.Count) issue(s) that lower the value: $(& $nameList $ranked)."
    } else {
        $code = 'good'; $title = 'Looks good'
        $reason = 'No problems found by the automatic checks.'
    }
    if ($notChecked.Count -gt 0) { $reason += " $($notChecked.Count) item(s) could not be checked." }

    $ask = New-Object System.Collections.Generic.List[string]
    foreach ($r in $ranked) { if ($r.AskSeller -and -not $ask.Contains($r.AskSeller)) { $ask.Add($r.AskSeller) } }

    return [pscustomobject]@{
        Code       = $code
        Title      = $title
        Reason     = $reason
        TopIssues  = @($ranked | Select-Object -First 3)
        AllIssues  = $ranked
        AskSeller  = @($ask)
        NotChecked = $notChecked
    }
}

# Names of the results shown as "key facts" in the .txt summary and in the JSON's machine block.
$KeyFactNames = @('Make/Model', 'Serial number', 'CPU', 'RAM', 'Drive', 'Battery health', 'Windows', 'BIOS')

function Save-Reports($verdict) {
    $facts = [ordered]@{}
    $factList = @()   # for the JSON: carries the Identifying flag, like the results do
    foreach ($n in $KeyFactNames) {
        $rows = @($script:Results | Where-Object { $_.Name -eq $n })
        if ($rows.Count -gt 0) {
            $facts[$n] = (($rows | ForEach-Object { $_.Value }) -join ' | ')
            $factList += [pscustomobject]@{ name = $n; value = $facts[$n]; identifying = [bool](@($rows | Where-Object { $_.Identifying }).Count) }
        }
    }
    $elapsed = Format-Elapsed $runTimer.Elapsed

    $data = [ordered]@{
        tool           = 'UsedLaptopCheck'
        version        = $ScriptVersion
        generated      = $runStarted.ToString('yyyy-MM-ddTHH:mm:ss')
        elapsedSeconds = [int]$runTimer.Elapsed.TotalSeconds
        admin          = [bool]$isAdmin
        options        = [ordered]@{ full = [bool]$Full; skipSpeedTest = [bool]$SkipSpeedTest; skipStress = [bool]$SkipStress }
        keyFacts       = $factList
        verdict        = [ordered]@{
            code       = $verdict.Code
            title      = $verdict.Title
            reason     = $verdict.Reason
            topIssues  = @($verdict.TopIssues | ForEach-Object { $_.Name })
            askSeller  = @($verdict.AskSeller)
            notChecked = @($verdict.NotChecked | ForEach-Object { $_.Name })
        }
        # .ToArray(), not @(...): in PowerShell 5.1 @() on a generic List throws "Argument types do not match".
        results        = $script:Results.ToArray()
    }
    $json = $null
    try { $json = ConvertTo-Json -InputObject $data -Depth 6 -ErrorAction Stop }
    catch { Write-Host "   Could not build the JSON results: $($_.Exception.Message)" -ForegroundColor Yellow }

    $L = New-Object System.Collections.Generic.List[string]
    $L.Add("USED LAPTOP CHECK v$ScriptVersion - summary")
    $L.Add("Checked: $($runStarted.ToString('yyyy-MM-dd HH:mm'))   Administrator: $isAdmin   Time taken: $elapsed")
    $L.Add('')
    $L.Add("VERDICT: $($verdict.Title.ToUpper())")
    $L.Add($verdict.Reason)
    if ($verdict.AllIssues.Count -gt 0) {
        $L.Add(''); $L.Add('Issues, most serious first:')
        $i = 0
        foreach ($r in $verdict.AllIssues) {
            $i++
            $L.Add(("  {0}. [{1}] {2}: {3}  ({4})" -f $i, $r.Status, $r.Name, $r.Value, $r.Severity))
            if ($r.Advice) { $L.Add("       $($r.Advice)") }
        }
    }
    if ($verdict.AskSeller.Count -gt 0) {
        $L.Add(''); $L.Add('Ask the seller:')
        foreach ($q in $verdict.AskSeller) { $L.Add("  - $q") }
    }
    if ($verdict.NotChecked.Count -gt 0) {
        $L.Add(''); $L.Add('Could not be checked: ' + (($verdict.NotChecked | ForEach-Object { $_.Name }) -join ', '))
    }
    $L.Add(''); $L.Add('Key facts:')
    foreach ($k in $facts.Keys) { $L.Add(("  {0,-15} {1}" -f $k, $facts[$k])) }
    $L.Add('')
    $L.Add('Still check by hand: keyboard, screen, trackpad, ports, speakers, hinges, fan, charger and the BIOS password.')
    $L.Add("Every result is in $reportBase.json. This report contains the laptop's serial number - share it carefully.")
    $txt = ($L -join "`r`n") + "`r`n"

    $utf8 = New-Object System.Text.UTF8Encoding $false
    foreach ($dir in @($OutDir, $PSScriptRoot, $env:TEMP)) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
        try {
            $txtPath  = Join-Path $dir "$reportBase.txt"
            $jsonPath = Join-Path $dir "$reportBase.json"
            [IO.File]::WriteAllText($txtPath, $txt, $utf8)
            if ($json) { [IO.File]::WriteAllText($jsonPath, $json, $utf8) } else { $jsonPath = '(not saved)' }
            return @($txtPath, $jsonPath)
        } catch {}
    }
    return @()
}

Write-Host "USED LAPTOP CHECK v$ScriptVersion  -  $(Get-Date -Format 'yyyy-MM-dd HH:mm')  -  Admin: $isAdmin" -ForegroundColor Cyan
if (-not $isAdmin) { Note "Not Administrator: SMART, event logs, BitLocker and TPM details will be missing." }

# Everything below runs inside try/finally, so the verdict and the report files are written even if
# something unexpected stops the run (or the user presses Ctrl+C).
try {

# ---------- 1. Identity ----------
Header "1. IDENTITY (compare with the ad and the sticker on the bottom)" 'Identity'
$cs = $null; $cpu = $null; $os = $null; $ramGB = 0
try {
    $cs   = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS
    $cpu  = Get-CimInstance Win32_Processor | Select-Object -First 1
    $os   = Get-CimInstance Win32_OperatingSystem
    # Many models already start with the maker ("HP" + "HP EliteBook 830 G6"): do not repeat it.
    $csMaker = ([string]$cs.Manufacturer).Trim(); $csModel = ([string]$cs.Model).Trim()
    $makeModel = if ($csMaker -and $csModel.StartsWith($csMaker, [StringComparison]::OrdinalIgnoreCase)) { $csModel } else { "$csMaker $csModel".Trim() }
    Say "Make/Model"    $makeModel
    Say "Serial number" $bios.SerialNumber -Identifying
    Say "BIOS"          "$($bios.SMBIOSBIOSVersion)  dated $(if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') } else { 'unknown' })  (rough age of the machine)"
    Say "CPU"           "$(([string]$cpu.Name).Trim())  ($($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads)"
    $ram   = @(Get-CimInstance Win32_PhysicalMemory)
    $ramGB = [math]::Round(($ram | Measure-Object Capacity -Sum).Sum / 1GB)
    $slots = (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object MemoryDevices -Sum).Sum
    Say "RAM" "$ramGB GB in $($ram.Count) of $slots slot(s)$(if ($ram.Count -gt 0) { ", $($ram[0].Speed) MHz" })"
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
    Say "Windows" "$($os.Caption) build $($os.BuildNumber), installed $(if ($os.InstallDate) { $os.InstallDate.ToString('yyyy-MM-dd') } else { 'unknown' })"
    if ($os.Caption -match 'Enterprise') {
        # On its own this is only information; the licence channel (section 2) and the locks (section 5) judge it.
        Say "Edition" "Enterprise (usually an ex-company laptop)" -Advice "The licence and lock checks below show whether that is a problem."
    }
    Note "System clock reads: $(Get-Date -Format 'yyyy-MM-dd HH:mm') (a wrong clock can mean a weak CMOS battery or an unset display unit)"
} catch { SectionFailed $_ }

# ---------- 2. Activation ----------
Header "2. WINDOWS ACTIVATION" 'Activation'
try {
    $lic = $null; $licRead = $true
    try {
        $lic = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationId='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction Stop | Select-Object -First 1
    } catch { $licRead = $false }
    $actAdvice = "Windows is not activated: it shows a watermark and locks some settings. A licence costs extra."
    $actAsk    = "Does it come with a valid Windows licence, and can you activate it before I pay?"
    if (-not $licRead) {
        Say "Activation" "Could not read the licence status" 'INFO'
    } elseif (-not $lic) {
        Say "Activation" "No Windows product key installed" -Sev Minor -Advice $actAdvice -Ask $actAsk -SellerFix
    } else {
        Say "Activation" $(if ($lic.LicenseStatus -eq 1) { 'Activated' } else { "Not activated (status $($lic.LicenseStatus))" }) 'PASS' `
            -Sev $(if ($lic.LicenseStatus -ne 1) { 'Minor' }) -Advice $actAdvice -Ask $actAsk -SellerFix

        # Licence channel. Description looks like "Windows(R) Operating System, VOLUME_KMSCLIENT channel";
        # ProductKeyChannel like "Volume:GVLK", "Volume:MAK", "OEM:DM", "Retail".
        # A KMS client re-activates against the company's KMS server every 180 days at most;
        # off that network it drops back to "not activated" when GracePeriodRemaining (minutes) runs out.
        $licDesc = [string]$lic.Description; $licKeyCh = [string]$lic.ProductKeyChannel
        $licDays = if ($lic.GracePeriodRemaining -gt 0) { [math]::Floor($lic.GracePeriodRemaining / 1440) } else { $null }
        if ($licDesc -match 'VOLUME_KMSCLIENT' -or $licKeyCh -match 'GVLK') {
            $kmsHost = [string]$lic.DiscoveredKeyManagementServiceMachineName
            if (-not $kmsHost) { $kmsHost = [string]$lic.KeyManagementServiceMachine }
            $licValue = "Volume (KMS client)$(if ($null -ne $licDays) { ", activation runs out in $licDays days" })"
            Say "Licence channel" $licValue -Sev Major -SellerFix `
                -Advice "Activated by a company server; this usually expires within about 6 months off their network" `
                -Ask "Can you install a retail or OEM Windows licence before I buy?"
            # Kept as its own row: it names the previous owner's organisation, so it is marked identifying.
            if ($kmsHost) { Say "KMS server" $kmsHost -Identifying }
        } elseif ($licDesc -match 'VOLUME_MAK' -or $licKeyCh -match 'MAK') {
            Say "Licence channel" "Volume (MAK key, company licence)" -Sev Minor -SellerFix `
                -Advice "Activated with a company volume key. It stays activated, but the licence may belong to the company, not the laptop." `
                -Ask "Does the Windows licence come with the laptop, and is it transferable?"
        } else {
            $licName = if ($licDesc -match 'OEM' -or $licKeyCh -match 'OEM') { 'OEM (came with the laptop)' }
                       elseif ($licDesc -match 'RETAIL' -or $licKeyCh -match 'Retail') { 'Retail' }
                       else { "$licKeyCh".Trim() }
            if ($licName) { Say "Licence channel" $licName 'PASS' } else { Say "Licence channel" "Not reported" 'INFO' }
        }
    }
} catch { SectionFailed $_ }

# ---------- 3. Battery ----------
Header "3. BATTERY" 'Battery'
try {
    # Battery variables use a $bat prefix: PowerShell names are case-insensitive, and $full would be the -Full switch.
    $batDesign = 0; $batFull = 0; $batCycles = $null; $capSource = $null
    $xml = Join-Path $env:TEMP "battery-check.xml"
    $script:TempFiles.Add($xml)
    try {
        powercfg /batteryreport /output $xml /xml | Out-Null
        if (Test-Path -LiteralPath $xml) {
            $raw = Get-Content -LiteralPath $xml -Raw
            $m = [regex]::Match($raw, '<DesignCapacity>(\d+)</DesignCapacity>');         if ($m.Success) { $batDesign = [long]$m.Groups[1].Value }
            $m = [regex]::Match($raw, '<FullChargeCapacity>(\d+)</FullChargeCapacity>'); if ($m.Success) { $batFull   = [long]$m.Groups[1].Value }
            $m = [regex]::Match($raw, '<CycleCount>(\d+)</CycleCount>');                 if ($m.Success) { $batCycles = $m.Groups[1].Value }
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
    if (-not $batCycles) {
        $cc = Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount | Select-Object -First 1
        if ($cc) { $batCycles = [string]$cc.CycleCount }
    }
    $batPresent = [bool](Get-CimInstance Win32_Battery) -or [bool]$bsd -or $batDesign -gt 0 -or $batFull -gt 0
    if ($capSource) {
        $pct = [math]::Round(100 * $batFull / $batDesign)
        if ($pct -gt 100) { $pct = 100 }
        Say "Design capacity" "$batDesign mWh"
        Say "Full charge now" "$batFull mWh  (source: $capSource)"
        $batSev = if ($pct -ge 80) { $null } elseif ($pct -ge 60) { 'Minor' } else { 'Major' }
        $batAdvice = if ($batSev -eq 'Major') { "Worn out: expect well under half the original runtime. Budget for a new battery." }
                     else { "Noticeably worn: shorter runtime than when new. Use it to haggle." }
        Say "Battery health" "$pct %  (80+ good, 60-80 fair, <60 replace)" 'PASS' -Sev $batSev -Advice $batAdvice `
            -Ask "Has the battery been replaced? Will you replace it or lower the price?"
    } elseif ($batPresent) {
        Say "Battery health" "Battery capacity unreadable on this laptop" 'INFO' -Advice "Unplug the charger for a few minutes and watch how fast the percentage drops."
    } else {
        Say "Battery" "No battery detected (missing, dead or a desktop)" -Sev DealBreaker `
            -Advice "The laptop switches off the moment it is unplugged, and a missing or dead battery can hide other damage." `
            -Ask "Where is the battery, and why is it not detected?"
    }
    if ($batCycles) {
        Say "Cycle count" $batCycles 'PASS' -Sev $(if ([int]$batCycles -ge 500) { 'Minor' }) -Advice "Many charge cycles: the battery will keep wearing faster from here."
    }
    if ($bsd) { Say "Battery model" "$($bsd.ManufactureName) $($bsd.DeviceName)" }
    $b = Get-CimInstance Win32_Battery | Select-Object -First 1
    if ($b) { Say "Charge now" "$($b.EstimatedChargeRemaining) %  ($(if (Test-OnBattery) { 'on battery' } else { 'on AC power' }))" }
} catch { SectionFailed $_ }

# ---------- 4. Storage ----------
Header "4. STORAGE" 'Storage'
$disks = @()
try {
    $askDrive = "Will you replace the drive before the sale?"
    try { $disks = @(Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.BusType -ne 'USB' }) } catch {}
    if ($disks.Count -eq 0) { Say "Drive" "Drive details not readable" 'INFO' }
    foreach ($pd in $disks) {
        Say "Drive" "$($pd.FriendlyName)  $([math]::Round($pd.Size/1GB)) GB  $($pd.MediaType)  $($pd.BusType)"
        if ($pd.HealthStatus -eq 'Healthy') { Say "Windows health" $pd.HealthStatus 'PASS' }
        elseif ($pd.HealthStatus -in 'Warning', 'Unhealthy') {
            Say "Windows health" $pd.HealthStatus -Sev DealBreaker -Advice "Windows itself reports this drive as unhealthy: it may fail soon and lose data." -Ask $askDrive
        } else { Say "Windows health" "Not reported ($($pd.HealthStatus))" 'INFO' }
        if ($pd.MediaType -eq 'HDD') {
            Say "Drive type" "Spinning hard drive" -Sev Minor -Advice "Hard disks are slow and fragile compared with an SSD. Budget for an SSD upgrade."
        }
        $rc = $pd | Get-StorageReliabilityCounter
        if ($rc) {
            if ($null -ne $rc.PowerOnHours) { Say "Power-on hours" "$($rc.PowerOnHours) h  (~$([math]::Round($rc.PowerOnHours/24)) days)" }
            if ($null -ne $rc.Wear) {
                Say "Wear used" "$($rc.Wear) %" 'PASS' -Sev $(if ($rc.Wear -ge 50) { 'Minor' }) -Advice "The SSD has used half or more of its rated life."
            }
            if ($null -ne $rc.Temperature) {
                Say "Drive temp" "$($rc.Temperature) C" 'PASS' -Sev $(if ($rc.Temperature -ge 70) { 'Minor' }) -Advice "The drive is running hot: check the fan and vents."
            }
            if ($rc.ReadErrorsTotal -gt 0 -or $rc.WriteErrorsTotal -gt 0) {
                Say "Drive errors" "read $($rc.ReadErrorsTotal) / write $($rc.WriteErrorsTotal)" -Sev Major `
                    -Advice "The drive has logged read/write errors: a sign it may be starting to fail." -Ask "Has this drive had any problems or been replaced?"
            }
        } else {
            Say "Wear / power-on hours" "Not readable for this drive" 'INFO' -Advice $(if (-not $isAdmin) { "Needs Administrator." } else { "This drive does not report them to Windows." })
        }
        if ($pd.BusType -eq 'NVMe') { Note "NVMe drive: the numbers above come from Windows' reliability counters." }
    }

    # Full SMART table (SATA drives, needs Administrator) - the same data CrystalDiskInfo shows.
    # Every attribute is recorded; by default the console only prints the problems.
    Write-Host ""
    Note $(if ($Full) { "SMART attributes (SATA drives):" } else { "SMART attributes (SATA drives) - only problems shown; use -Full for the whole table:" })
    $smartDrives = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_ATAPISmartData)
    if ($smartDrives.Count -eq 0) {
        Say "SMART table" "Not available (NVMe drive, RAID mode, or not Administrator)" 'INFO' `
            -Advice "Normal for NVMe drives: Windows' own wear and error numbers above are used instead."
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
                $judged = $true; $sev = $null; $adv = ''; $ask = ''; $shown = "$rawv"
                switch ($id) {
                    5   { if ($rawv -gt 0) { $sev = 'Major' }; $adv = "The drive has swapped out bad sectors: it is wearing out. Back up often and watch the number."; $ask = "Has this drive had any problems or been replaced?" }
                    196 { if ($rawv -gt 0) { $sev = 'Major' }; $adv = "The drive has swapped out bad sectors: it is wearing out. Back up often and watch the number."; $ask = "Has this drive had any problems or been replaced?" }
                    187 { if ($rawv -gt 0) { $sev = 'Major' }; $adv = "Errors the drive could not correct: some data may already have been lost."; $ask = "Has this drive had any problems or been replaced?" }
                    197 { if ($rawv -gt 0) { $sev = 'DealBreaker' }; $adv = "Sectors waiting to be remapped: the drive is actively failing."; $ask = $askDrive }
                    198 { if ($rawv -gt 0) { $sev = 'DealBreaker' }; $adv = "Sectors the drive could not read in its own self-test: the drive is failing."; $ask = $askDrive }
                    199 { if ($rawv -gt 0) { $sev = 'Minor' }; $adv = "Data transfer errors, usually a loose or faulty internal cable." }
                    { $_ -in 177, 231, 233 } { $shown = "$cur % left (normalized)"; if ($cur -lt 50) { $sev = 'Minor' }; $adv = "The SSD has used more than half of its rated life." }
                    9   { $judged = $false; $shown = "$rawv h (~$([math]::Round($rawv/24)) days)" }
                    194 { $judged = $false; $shown = "$($rawv -band 0xFF) C" }
                    12  { $judged = $false }
                }
                $smartRead++
                if ($sev) { $smartBad++ }
                Say $names[$id] $shown $(if ($judged) { 'PASS' }) -Sev $sev -Advice $adv -Ask $ask -Quiet:(-not ($Full -or $sev))
            }
        }
        if (-not $Full -and $smartRead -gt 0 -and $smartBad -eq 0) { Note "$smartRead SMART attributes read, no problems." }
        $pf = Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus
        if ($pf) {
            $bad = @($pf | Where-Object { $_.PredictFailure }).Count
            Say "Drive predicts failure" $(if ($bad -gt 0) { 'YES - the drive says it is failing' } else { 'No' }) 'PASS' `
                -Sev $(if ($bad -gt 0) { 'DealBreaker' }) -Advice "The drive itself predicts it will fail soon. Do not buy without a new drive." -Ask $askDrive
        }
    }
    Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | ForEach-Object {
        Say "Volume $($_.DeviceID)" "$([math]::Round($_.FreeSpace/1GB)) GB free of $([math]::Round($_.Size/1GB)) GB"
    }
} catch { SectionFailed $_ }

# Disk speed test (write only - read speed right after writing is served from cache)
Write-Host ""
if ($SkipSpeedTest) {
    Note "Disk speed test skipped (-SkipSpeedTest)."
} else {
    # Two short write-through passes (at most 128 MB and ~4.5 s each, under 10 s in total), best one counts.
    # Write-through sends every 4 MB block to the drive instead of the RAM cache, and best-of-2 smooths out
    # a pass slowed by antivirus or background activity (measured on a SATA SSD: 132-218 MB/s with the old
    # single buffered 256 MB pass, 242-262 MB/s this way).
    Note "Disk speed test: two short write passes to a temp file (deleted afterwards)..."
    $spdFile = Join-Path $env:TEMP 'disktest.bin'
    $script:TempFiles.Add($spdFile)
    $spdStream = $null
    try {
        # Judge against the drive that holds %TEMP% (where the file is written).
        $spdDisk = $null
        try {
            $spdDiskNo = (Get-Partition -DriveLetter $env:TEMP.Substring(0, 1) -ErrorAction Stop | Select-Object -First 1).DiskNumber
            $spdDisk = $disks | Where-Object { [string]$_.DeviceId -eq [string]$spdDiskNo } | Select-Object -First 1
        } catch {}
        if (-not $spdDisk -and $disks.Count -eq 1) { $spdDisk = $disks[0] }
        $spdKind = 'unknown'
        if ($spdDisk) {
            if ($spdDisk.BusType -eq 'NVMe') { $spdKind = 'NVMe' }
            elseif ($spdDisk.MediaType -eq 'HDD') { $spdKind = 'HDD' }
            elseif ($spdDisk.MediaType -eq 'SSD') { $spdKind = 'SATA SSD' }
        }
        # Per drive type: at or above Good = PASS; between Floor and Good = grey zone, Minor at most; below Floor = Major.
        $spdLimits = @{ 'NVMe' = @{ Good = 300; Floor = 150 }; 'SATA SSD' = @{ Good = 150; Floor = 60 }; 'HDD' = @{ Good = 60; Floor = 30 } }

        $spdBuf = New-Object byte[] (4MB)
        (New-Object Random).NextBytes($spdBuf)
        $spdBest = 0; $spdPasses = 0
        $spdBudget = [Diagnostics.Stopwatch]::StartNew()
        for ($pass = 1; $pass -le 2; $pass++) {
            if ($pass -eq 2 -and $spdBudget.Elapsed.TotalSeconds -gt 5) { break }   # slow drive: one pass is enough
            $spdStream = New-Object IO.FileStream($spdFile, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
            $sw = [Diagnostics.Stopwatch]::StartNew(); $spdBytes = 0
            while ($spdBytes -lt 128MB -and $sw.Elapsed.TotalSeconds -lt 4.5) { $spdStream.Write($spdBuf, 0, $spdBuf.Length); $spdBytes += $spdBuf.Length }
            $spdStream.Flush($true); $sw.Stop()
            $spdStream.Dispose(); $spdStream = $null
            $spdPasses++
            $spdMBs = [math]::Round(($spdBytes / 1MB) / $sw.Elapsed.TotalSeconds)
            if ($spdMBs -gt $spdBest) { $spdBest = $spdMBs }
        }

        if ($spdKind -eq 'unknown') {
            Say "Write speed" "$spdBest MB/s  (drive type unknown, not judged)" 'INFO'
        } else {
            $lim = $spdLimits[$spdKind]
            $spdSev = if ($spdBest -ge $lim.Good) { $null } elseif ($spdBest -ge $lim.Floor) { 'Minor' } else { 'Major' }
            $spdAdvice = if ($spdSev -eq 'Major') { "Very slow for a $spdKind drive: it may be worn, failing or a very cheap model. The laptop will feel sluggish." }
                         else { "A bit slow for a $spdKind drive (background tasks can cause this). Fine for everyday use." }
            Say "Write speed" "$spdBest MB/s  ($spdKind, best of $spdPasses; good is $($lim.Good)+)" 'PASS' -Sev $spdSev -Advice $spdAdvice
        }
    } catch {
        Say "Write speed" "Could not run the speed test" 'INFO'
    } finally {
        # Always remove the temp file, even if the write failed half-way (the outer finally checks again).
        if ($spdStream) { try { $spdStream.Dispose() } catch {} }
        if (Test-Path -LiteralPath $spdFile) { Remove-Item -LiteralPath $spdFile -Force }
    }
}

# ---------- 5. Locks ----------
Header "5. COMPANY / OWNER LOCKS (should all be 'No')" 'Locks'
$sb = $null; $uefi = $null
try {
    $askRelease = "Can you remove it from the company's management and show me it is released, before I pay?"
    $dsreg = dsregcmd /status 2>$null
    # Fields such as MdmUrl are simply absent when not enrolled: return '' instead of indexing a null match.
    $dsregValue = { param($pattern) $mt = $dsreg | Select-String $pattern | Select-Object -First 1; if ($mt) { $mt.Matches[0].Groups[1].Value } else { '' } }
    if (-not $dsreg) {
        Say "Azure AD / MDM" "Could not read (dsregcmd gave no output)" 'INFO'
    } else {
        $aad = & $dsregValue 'AzureAdJoined\s*:\s*(\w+)'
        $mdm = & $dsregValue 'MdmUrl\s*:\s*(\S+)'
        Say "Azure AD joined" $(if ($aad) { $aad } else { 'NO' }) 'PASS' -Sev $(if ($aad -eq 'YES') { 'DealBreaker' }) -SellerFix `
            -Advice "Joined to a company account: the company can lock or wipe it, and it can re-lock itself after a reset." -Ask $askRelease
        Say "MDM enrolled" $(if ($mdm) { $mdm } else { 'No' }) 'PASS' -Sev $(if ($mdm) { 'DealBreaker' }) -SellerFix `
            -Advice "Enrolled in device management: the company can control, lock or wipe it remotely." -Ask $askRelease
    }
    $dom = & $dsregValue 'DomainJoined\s*:\s*(\w+)'
    $domJoined = ($dom -eq 'YES') -or [bool]$cs.PartOfDomain
    Say "Domain joined" $(if ($domJoined) { "YES ($($cs.Domain))" } else { 'NO' }) 'PASS' -Sev $(if ($domJoined) { 'DealBreaker' }) -SellerFix -Identifying:$domJoined `
        -Advice "Joined to a company network domain: it is still set up as a company PC." -Ask "Can you remove it from the domain and reset Windows before I pay?"

    $mgmtPat = 'TeamViewer|AnyDesk|Absolute|Computrace|Intune|CrowdStrike|Sophos|SentinelOne|ManageEngine|Kaseya|ConnectWise|ScreenConnect|Splashtop|LogMeIn|Citrix|Zscaler|Forcepoint|Carbon Black|Tanium'
    $mgmt = @(Get-Service | Where-Object { $_.DisplayName -match $mgmtPat -or $_.Name -match $mgmtPat })
    $mgmtNames = ($mgmt | Select-Object -First 4 | ForEach-Object { $_.DisplayName }) -join '; '
    Say "Management/remote sw" $(if ($mgmt.Count -gt 0) { $mgmtNames } else { 'None found' }) 'PASS' -Sev $(if ($mgmt.Count -gt 0) { 'Major' }) -SellerFix `
        -Advice "Company or remote-control software is installed: someone else may be able to watch, control or lock this laptop." `
        -Ask "Can you uninstall the remote-control / management software (or reset Windows) before I pay?"

    $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive
    if ($bl) {
        Say "BitLocker ($env:SystemDrive)" "$($bl.ProtectionStatus)" 'PASS' -Sev $(if ($bl.ProtectionStatus -eq 'On') { 'Major' }) -SellerFix `
            -Advice "The drive is encrypted: without the recovery key, a reset or BIOS change can lock you out." `
            -Ask "Can you turn BitLocker off, or give me the recovery key?"
    } else {
        Say "BitLocker ($env:SystemDrive)" "Not readable" 'INFO' -Advice $(if (-not $isAdmin) { "Needs Administrator." } else { "Not available on this Windows edition." })
    }

    $tpm = Get-Tpm
    if ($tpm -and $null -ne $tpm.TpmPresent) {
        Say "TPM" "Present: $($tpm.TpmPresent)  Ready: $($tpm.TpmReady)" 'PASS' -Sev $(if (-not $tpm.TpmPresent) { 'Minor' }) `
            -Advice "No TPM found: Windows 11 and BitLocker need one. Often it is just switched off in the BIOS."
    } else {
        Say "TPM" "Not readable" 'INFO' -Advice $(if (-not $isAdmin) { "Needs Administrator." } else { "Windows did not report a TPM." })
    }
    if ($isAdmin) {
        $uefi = $true
        try { $sb = Confirm-SecureBootUEFI -ErrorAction Stop } catch { $uefi = $false }
    }
    if ($null -ne $sb) {
        Say "Secure Boot" $(if ($sb) { 'On' } else { 'Off' }) 'PASS' -Sev $(if (-not $sb) { 'Minor' }) `
            -Advice "Secure Boot is off: a security feature that can usually be switched on in the BIOS in a minute."
    } elseif (-not $isAdmin) {
        Say "Secure Boot" "Not readable" 'INFO' -Advice "Needs Administrator."
    } else {
        Say "Secure Boot" "Not available (legacy BIOS mode)" 'INFO'
    }
    $users = @(Get-LocalUser | Where-Object { $_.Enabled } | ForEach-Object { $_.Name })
    if ($users.Count -gt 0) { Say "Local accounts" ($users -join ', ') -Identifying }
    Note "(By hand: press F10 or F2 at boot - the BIOS must open with NO password prompt.)"
} catch { SectionFailed $_ }

# ---------- 6. Stability history ----------
Header "6. STABILITY HISTORY (last 30 days of Windows logs)" 'Stability'
try {
    if (-not $isAdmin) {
        Say "Event logs" "Not checked" 'INFO' -Advice "Crash and error history needs Administrator. Run it again and approve the admin prompt."
    } else {
        $askCrash = "Why has it been crashing? Has anything been repaired or replaced?"
        $since = (Get-Date).AddDays(-30)
        $kpEvents = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-Kernel-Power'; Id=41; StartTime=$since })
        $kpCrash  = @($kpEvents | Where-Object { $_.Properties[0].Value -ne 0 }).Count
        $kpPower  = $kpEvents.Count - $kpCrash
        $bsod = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WER-SystemErrorReporting'; Id=1001; StartTime=$since }).Count
        $dsk  = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='disk'; Id=7,11,51,153; StartTime=$since }).Count
        $whea = @(Get-WinEvent -FilterHashtable @{ LogName='System'; ProviderName='Microsoft-Windows-WHEA-Logger'; StartTime=$since }).Count
        Say "Power loss / forced off" "$kpPower" 'PASS' -Sev $(if ($kpPower -gt 0) { 'Minor' }) `
            -Advice "Forced power-offs or power loss. Common on shop display units that are switched off at closing time." `
            -Ask "Has it been switched off at the wall a lot, for example as a display unit?"
        Say "Crash restarts" "$kpCrash" 'PASS' -Sev $(if ($kpCrash -gt 0) { 'DealBreaker' }) `
            -Advice "Windows crashed and restarted by itself recently: often a hardware fault (memory, overheating, drive)." -Ask $askCrash
        Say "Blue screens (BSOD)" "$bsod" 'PASS' -Sev $(if ($bsod -gt 0) { 'DealBreaker' }) `
            -Advice "Blue-screen crashes recently: often a hardware or driver fault." -Ask $askCrash
        Say "Disk errors" "$dsk" 'PASS' -Sev $(if ($dsk -gt 0) { 'Major' }) `
            -Advice "Windows logged disk errors: the drive or its connection may be failing." -Ask "Has this drive had any problems or been replaced?"
        Say "Hardware errors (WHEA)" "$whea" 'PASS' -Sev $(if ($whea -gt 0) { 'Major' }) `
            -Advice "The processor, memory or motherboard reported hardware errors." -Ask "Has the laptop had any repairs?"
        Note "(A freshly reinstalled Windows will show 0 - that only means the log is new.)"
    }
} catch { SectionFailed $_ }

# ---------- 7. Hardware present ----------
Header "7. HARDWARE PRESENT" 'Hardware'
try {
    try {
        $wifi = @(Get-NetAdapter -ErrorAction Stop | Where-Object {
            ($_.Name -like '*Wi-Fi*' -or $_.InterfaceDescription -match 'Wi-Fi|WiFi|802\.11|Wireless-AC|Wireless LAN|WLAN') -and
            $_.InterfaceDescription -notmatch 'LTE|WWAN|Mobile Broadband'
        })
        Say "Wi-Fi adapter" $(if ($wifi.Count -gt 0) { $wifi[0].InterfaceDescription } else { 'NOT FOUND' }) 'PASS' -Sev $(if ($wifi.Count -eq 0) { 'Major' }) `
            -Advice "No Wi-Fi adapter found: it may be missing, broken, or switched off in the BIOS." `
            -Ask "Why is there no Wi-Fi? Can you show it connecting to a network?"
    } catch { Say "Wi-Fi adapter" "Could not read the network adapters" 'INFO' }

    try {
        $bt = @(Get-PnpDevice -Class Bluetooth -ErrorAction Stop | Where-Object { $_.Status -eq 'OK' })
        Say "Bluetooth" $(if ($bt.Count -gt 0) { 'Found' } else { 'Not found' }) 'PASS' -Sev $(if ($bt.Count -eq 0) { 'Minor' }) `
            -Advice "No working Bluetooth found: it may be switched off, missing a driver, or not fitted."
    } catch { Say "Bluetooth" "Not found" -Sev Minor -Advice "No working Bluetooth found: it may be switched off, missing a driver, or not fitted." }
    # (Get-PnpDevice errors when a class has no devices at all, so a failure there means "not found".)

    $cam = @(Get-PnpDevice -Class Camera, Image | Where-Object { $_.Status -eq 'OK' })
    Say "Webcam" $(if ($cam.Count -gt 0) { $cam[0].FriendlyName } else { 'Not found' }) 'PASS' -Sev $(if ($cam.Count -eq 0) { 'Minor' }) `
        -Advice "No working webcam found: it may have a privacy switch, be disabled in the BIOS, or be broken." `
        -Ask "Does the webcam work? Is there a privacy shutter or switch?"
    $aud = @(Get-PnpDevice -Class AudioEndpoint | Where-Object { $_.Status -eq 'OK' })
    Say "Audio devices" "$($aud.Count) found" 'PASS' -Sev $(if ($aud.Count -eq 0) { 'Minor' }) `
        -Advice "No working audio device found. Test the speakers and headphone socket by hand."
    $fp = @(Get-PnpDevice | Where-Object { $_.FriendlyName -match 'fingerprint' -and $_.Status -eq 'OK' })
    if ($fp.Count -gt 0) { Say "Fingerprint reader" $fp[0].FriendlyName 'PASS' }
    $badDev = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -ne 0 })
    $badList = ($badDev | Select-Object -First 5 | ForEach-Object { "$($_.Name) (code $($_.ConfigManagerErrorCode))" }) -join '; '
    Say "Devices with errors" $(if ($badDev.Count -gt 0) { "$($badDev.Count): $badList" } else { '0' }) 'PASS' -Sev $(if ($badDev.Count -gt 0) { 'Minor' }) `
        -Advice "Usually just missing drivers or a pending restart; Windows Update often fixes it."
} catch { SectionFailed $_ }

# ---------- 7b. Windows 11 readiness (only on Windows 10) ----------
if ($os -and [int]$os.BuildNumber -lt 22000) {
    Header "7b. WINDOWS 11 READINESS (this PC runs Windows 10)" 'Windows 11 readiness'
    try {
        $w11Advice = "Windows 10 no longer gets free security updates; this laptop may not upgrade to Windows 11 as it is."
        $t2 = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm
        $spec = if ($t2) { [string]$t2.SpecVersion } else { '' }
        if ($spec -match '^2\.0') { Say "TPM 2.0" "Present ($spec)" 'PASS' }
        elseif (-not $isAdmin) { Say "TPM 2.0" "Not readable" 'INFO' -Advice "Needs Administrator." }
        else { Say "TPM 2.0" "Not found" -Sev Minor -Advice "Check the BIOS for TPM / Intel PTT / AMD fTPM and switch it on. $w11Advice" }
        if ($null -eq $uefi) { Say "UEFI + Secure Boot" "Not readable" 'INFO' -Advice "Needs Administrator." }
        elseif (-not $uefi) { Say "UEFI + Secure Boot" "Legacy BIOS mode" -Sev Minor -Advice "Windows 11 needs UEFI mode. $w11Advice" }
        else { Say "UEFI + Secure Boot" "UEFI (Secure Boot is $(if ($sb) { 'on' } else { 'off, can be enabled' }))" 'PASS' }
        Say "RAM (needs 4 GB+)" "$ramGB GB" 'PASS' -Sev $(if ($ramGB -lt 4) { 'Minor' }) -Advice "Too little memory for Windows 11. $w11Advice"
        $diskGB = [math]::Round(((Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' } | Measure-Object Size -Maximum).Maximum) / 1GB)
        Say "Storage (needs 64 GB+)" "$diskGB GB" 'PASS' -Sev $(if ($diskGB -lt 64) { 'Minor' }) -Advice "Too little storage for Windows 11. $w11Advice"
        Note "Windows 11 needs Intel 8th gen / AMD Ryzen 2000 or newer. Check Microsoft's supported-CPU list."
    } catch { SectionFailed $_ }
}

# ---------- 8. CPU stress test ----------
$stressSec = if ($Full) { 90 } else { 30 }
Header "8. CPU STRESS TEST ($stressSec seconds - best with the charger PLUGGED IN)" 'Stress test'
if ($SkipStress) {
    Note "Skipped (-SkipStress)."
} else {
    $clocks = @(); $maxT = 0; $onBattStart = $false
    try {
        $onBattStart = Test-OnBattery
        if ($onBattStart) { Say "Power source" "On battery - running anyway; the clock result will not be judged" }

        # One runspace per logical CPU, all inside this process. The pool is opened BEFORE the timer
        # starts, so start-up cost does not skew the first clock samples (Start-Job spawned a
        # powershell.exe per thread). Each worker also has its own deadline in case cleanup fails.
        # The work is SHA-256 over an in-memory buffer: one .NET call loops natively, so threads do
        # not stall each other on garbage collection the way a PowerShell math loop does
        # (measured: ~100% load vs ~75-85% for a [math]::Sqrt loop). Nothing is written to disk.
        $threads = [int]$cpu.NumberOfLogicalProcessors
        if ($threads -lt 1) { $threads = [Environment]::ProcessorCount }
        $script:StressSync = [hashtable]::Synchronized(@{ Stop = $false })
        $burn = {
            param($sync, $maxSeconds)
            $end = [DateTime]::UtcNow.AddSeconds($maxSeconds)
            $h = [Security.Cryptography.SHA256]::Create()
            $buf = New-Object byte[] (1MB)
            try {
                while (-not $sync.Stop -and [DateTime]::UtcNow -lt $end) { [void]$h.ComputeHash($buf) }
            } finally { $h.Dispose() }
        }
        $script:StressPool = [RunspaceFactory]::CreateRunspacePool($threads, $threads)
        $script:StressPool.Open()
        for ($n = 0; $n -lt $threads; $n++) {
            $ps = [PowerShell]::Create()
            $ps.RunspacePool = $script:StressPool
            [void]$ps.AddScript($burn).AddArgument($script:StressSync).AddArgument($stressSec + 15)
            $script:StressWorkers += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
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
        Say "Stress test" "Could not run ($($_.Exception.Message))" 'INFO'
    } finally {
        Stop-StressTest   # also called by the outer finally, in case Ctrl+C lands outside this block
    }

    try {
        if ($clocks.Count -gt 0) {
            $askCooling = "When was it last cleaned inside (fan, thermal paste)?"
            $onBatt = $onBattStart -or (Test-OnBattery)
            $first = ($clocks | Select-Object -First 3 | Measure-Object -Average).Average
            $last  = ($clocks | Select-Object -Last 3  | Measure-Object -Average).Average
            # Heat is judged TOGETHER with throttling. Thin U-series laptops often touch 95-100 C briefly while
            # healthy, and the ACPI thermal zone is not the core temperature, so heat alone is at most Minor:
            #   95 C+ and clock drop over 40%     -> Major (cooling is not coping)
            #   95 C+ with clocks holding         -> Minor (runs hot, fan may need cleaning)
            #   85-94 C                           -> PASS with a note
            #   clock drop over 40% without 95 C+ -> Minor on the clock line (weak charger, power limits, dust)
            # On battery the clocks are not judged, so 95 C+ is Minor at most.
            $throttled = $null; $clkText = $null
            if ($first -and $last) {
                $dropPct = [math]::Round(100 * (1 - $last / $first))
                $clkText = "$([math]::Round($first)) -> $([math]::Round($last)) MHz  ($(if ($dropPct -ge 0) { "-$dropPct" } else { "+$(-$dropPct)" })%)"
                if (-not $onBatt) { $throttled = ($last -lt ($first * 0.6)) }
            }
            $hot = $maxT -ge 95
            if ($clkText) {
                if ($onBatt) {
                    Say "Clock start -> end" "$clkText  (on battery, not judged)" 'INFO' -Advice "Laptops slow down on battery by design. Plug in the charger and run it again to judge this."
                } elseif ($hot -and $throttled) {
                    Say "Clock start -> end" "$clkText  (judged with the peak temperature)"
                } else {
                    Say "Clock start -> end" $clkText 'PASS' -Sev $(if ($throttled) { 'Minor' }) `
                        -Advice "The processor slowed down a lot under load: often a weak charger, power limits, or dust in the cooler." -Ask $askCooling
                }
            }
            if ($maxT -gt 0) {
                if ($hot -and $throttled) {
                    Say "Peak temp" "$maxT C, and the clock dropped over 40%" -Sev Major -Ask $askCooling `
                        -Advice "Very hot AND slowing down hard: the cooling is not coping. It needs cleaning or new thermal paste."
                } elseif ($hot) {
                    Say "Peak temp" "$maxT C$(if ($null -ne $throttled) { ', clocks holding' })" -Sev Minor -Ask $askCooling `
                        -Advice "Runs hot, fan may need cleaning. Thin laptops often touch 95-100 C briefly while healthy."
                } elseif ($maxT -ge 85) {
                    Say "Peak temp" "$maxT C" 'PASS' -KeepAdvice -Advice "Warm under load, which is normal for thin laptops."
                } else {
                    Say "Peak temp" "$maxT C" 'PASS'
                }
            } else {
                Say "Peak temp" "Not readable on this laptop" 'INFO' -Advice "This laptop does not report a temperature to Windows. Feel the bottom and listen to the fan."
            }
            Note "Did it freeze, restart, or sound like grinding? That is a reason to walk away."
        }
    } catch { SectionFailed $_ }
}

# ---------- 9. Hands-on checklist ----------
# TODO: the hands-on checklist (keyboard, screen, trackpad, ports, speakers, webcam, fingerprint,
# hinges, case, fan, charger, BIOS password) moves to the HTML report, with links to tools\*.html.

} finally {
    # ---------- Cleanup FIRST: nothing here writes output, so it runs even while Ctrl+C is stopping the script ----------
    Stop-StressTest
    Remove-TempFiles

    # ---------- Verdict + reports (always, even after an error or Ctrl+C) ----------
    $runTimer.Stop()
    $verdict = Get-Verdict
    Header "VERDICT" 'Verdict'
    $vColor = switch ($verdict.Code) { 'walk-away' { 'Red' } 'seller-fix' { 'Magenta' } 'haggle' { 'Yellow' } default { 'Green' } }
    Write-Host ""
    Write-Host "   >>> $($verdict.Title.ToUpper()) <<<" -ForegroundColor $vColor
    Write-Host "   $($verdict.Reason)" -ForegroundColor $vColor
    if ($verdict.TopIssues.Count -gt 0) {
        Write-Host ""
        Write-Host "   Top issues:" -ForegroundColor White
        $i = 0
        foreach ($r in $verdict.TopIssues) {
            $i++
            Write-Host ("     {0}. [{1}] {2}: {3}" -f $i, $r.Status, $r.Name, $r.Value) -ForegroundColor $(if ($r.Status -eq 'FAIL') { 'Red' } else { 'Yellow' })
            if ($r.Advice) { Write-Host "        $($r.Advice)" -ForegroundColor DarkGray }
        }
        if ($verdict.AllIssues.Count -gt 3) { Write-Host "     ...and $($verdict.AllIssues.Count - 3) more (see the report)." -ForegroundColor DarkGray }
    }
    if ($verdict.AskSeller.Count -gt 0) {
        Write-Host ""
        Write-Host "   Ask the seller:" -ForegroundColor White
        foreach ($q in $verdict.AskSeller) { Write-Host "     - $q" -ForegroundColor Cyan }
    }
    if ($verdict.NotChecked.Count -gt 0) {
        Write-Host ""
        Write-Host ("   Could not be checked: " + (($verdict.NotChecked | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Gray
    }
    Write-Host ""
    Write-Host "   Still check by hand: keyboard, screen, trackpad, ports, speakers, hinges, fan, charger and the BIOS password." -ForegroundColor Cyan
    Write-Host "   Before paying: get a receipt with the serial number, and the warranty in writing." -ForegroundColor Cyan
    Write-Host "   Total time: $(Format-Elapsed $runTimer.Elapsed)" -ForegroundColor DarkGray
    $saved = @(Save-Reports $verdict)
    if ($saved.Count -gt 0) {
        Write-Host "   Report saved: $($saved[0])" -ForegroundColor DarkGray
        Write-Host "   All results:  $($saved[1])" -ForegroundColor DarkGray
        Write-Host "   (They contain the laptop's serial number - share them carefully.)" -ForegroundColor DarkGray
    } else {
        Write-Host "   Could not save the report files (no writable folder)." -ForegroundColor Yellow
    }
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
