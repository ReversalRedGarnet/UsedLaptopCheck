<#
.SYNOPSIS
    Used / refurbished laptop check for Windows 10 and 11 (v4.4).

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

.PARAMETER FromJson
    Do not run the checks: build the HTML report from a saved results file (a report-*.json, or one of
    the samples in test\) and open it. The .html is written next to the .json, or into -OutDir.

.PARAMETER NoOpen
    Do not open the HTML report in the browser at the end.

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
    [string]$FromJson,
    [switch]$NoOpen,
    # Internal: set only by the script's own elevated relaunch, so that window waits for one key at the end.
    [Parameter(DontShow)][switch]$LaunchedElevated
)

$ScriptVersion = '4.4'
$ErrorActionPreference = 'SilentlyContinue'
# -Verbose (a built-in switch, from [CmdletBinding()]) prints every check like older versions; by default
# the console shows one line per section. PowerShell's own verbose messages stay off either way.
$script:VerboseOut = [bool]$PSBoundParameters['Verbose']
$VerbosePreference = 'SilentlyContinue'
# -Yes and -SkipManual are accepted for old instructions but do nothing: the run never asks questions.

# Exit code that tells Run-Check.bat "the elevated window has taken over, close the launcher".
$HandOffExitCode = 99

# ---------- 0. Administrator ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $NoElevate -and -not $FromJson) {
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
        Write-Host "Admin was declined. Continuing with fewer checks (see the list below)." -ForegroundColor Yellow
        Write-Host ""
    }
}

$runTimer = [Diagnostics.Stopwatch]::StartNew()
$runStarted = Get-Date
try { $Host.UI.RawUI.WindowTitle = 'Used Laptop Check' } catch {}

$serialForName = if ($FromJson) { '' } else { ((Get-CimInstance Win32_BIOS).SerialNumber -replace '[^A-Za-z0-9]', '') }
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

# Milliseconds per section (and per newer check), saved in the JSON as timingsMs to keep runtime visible.
$script:Timings = [ordered]@{}
$script:SectionStartMs = 0
function Save-Timing([string]$Name, [double]$StartMs) { $script:Timings[$Name] = [int]($runTimer.Elapsed.TotalMilliseconds - $StartMs) }

# ---------- console ----------
# Default: one line per section, e.g. "  [ 4/8] Storage ............. ISSUE   (14 s)", written as
# "running" when the section starts and overwritten in place (`r) when it ends. -Verbose: every check.
# Console text is ASCII only: Windows PowerShell 5.1 consoles can mangle other characters.
$SectionInfo = @{
    'Identity' = @('1', 'Identity'); 'Activation' = @('2', 'Windows activation'); 'Battery' = @('3', 'Battery')
    'Storage' = @('4', 'Storage'); 'Locks' = @('5', 'Company locks'); 'Stability' = @('6', 'Stability history')
    'Hardware' = @('7', 'Hardware present'); 'Windows 11 readiness' = @('7b', 'Windows 11 upgrade'); 'Stress test' = @('8', 'CPU stress test')
}
$script:LinePrefix = ''
$script:LineOpen = $false

# Detail line: only with -Verbose.
function Write-Detail([string]$Text, [string]$Color = 'Gray') { if ($script:VerboseOut) { Write-Host $Text -ForegroundColor $Color } }

# Rewrite the open section line in place, e.g. "running 18/30 s".
function Write-SectionProgress([string]$Text) {
    if ($script:VerboseOut -or -not $script:LineOpen) { return }
    Write-Host ("`r" + $script:LinePrefix + $Text.PadRight(44)) -NoNewline
}

# OK / ISSUE / PARTLY (some items could not be checked) / SKIPPED, from this section's results.
function Get-SectionStatus([string]$Sec) {
    $rows = @($script:Results | Where-Object { $_.Section -eq $Sec })
    if (@($rows | Where-Object { $_.Status -eq 'FAIL' }).Count) { return @('ISSUE', 'Red') }
    if (@($rows | Where-Object { $_.Status -eq 'WARN' }).Count) { return @('ISSUE', 'Yellow') }
    if ($rows.Count -eq 0) { return @('SKIPPED', 'DarkGray') }
    if (@($rows | Where-Object { $_.Status -eq 'INFO' -and $_.Kind -eq 'Check' }).Count) { return @('PARTLY', 'Gray') }
    return @('OK', 'Green')
}

function Complete-SectionLine {
    if ($script:VerboseOut -or -not $script:LineOpen) { return }
    $st = Get-SectionStatus $script:Section
    $ms = $script:Timings["section: $($script:Section)"]
    $secs = if ($ms -lt 1000) { '<1 s' } else { "$([math]::Round($ms / 1000)) s" }
    Write-Host ("`r" + $script:LinePrefix) -NoNewline
    Write-Host (("{0,-8}({1})" -f $st[0], $secs).PadRight(44)) -ForegroundColor $st[1]
    $script:LineOpen = $false
}

function Header([string]$Title, [string]$Section) {
    if ($script:Section -ne 'Start') { Save-Timing "section: $($script:Section)" $script:SectionStartMs; Complete-SectionLine }
    $script:SectionStartMs = $runTimer.Elapsed.TotalMilliseconds
    $script:Section = if ($Section) { $Section } else { $Title }
    if ($script:VerboseOut) { Write-Host ""; Write-Host "=== $Title ===" -ForegroundColor Cyan; return }
    $info = $SectionInfo[$script:Section]
    if ($info) {
        $label = $info[1] + ' '
        $script:LinePrefix = ("  [{0,2}/8] {1} " -f $info[0], ($label + ('.' * [math]::Max(3, 24 - $label.Length))))
        $script:LineOpen = $true
        Write-Host ($script:LinePrefix + 'running') -NoNewline
    }
}
function Note($t) { Write-Detail "      $t" 'DarkGray' }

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
    if ($Quiet -or -not $script:VerboseOut) { return }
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
$script:PohHours      = $null   # drive power-on hours, filled in by the storage section for the age line
$script:PowerCycles   = $null   # drive power cycles (SMART 12), for the same sanity check
$script:DriveUnbranded = $false # a no-name drive: its SMART readings are not trusted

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
# MIRRORED by combineVerdict() in templates\report.html (the HTML report adds the hands-on answers):
# change both together.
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
    # Facts can carry a question too (e.g. Windows 10 ESU enrolment): asked after the issues.
    foreach ($r in $script:Results) { if ($r.Kind -eq 'Fact' -and $r.AskSeller -and -not $ask.Contains($r.AskSeller)) { $ask.Add($r.AskSeller) } }

    return [pscustomobject]@{
        Code       = $code
        Title      = $title
        Reason     = $reason
        TopIssues  = @($ranked | Select-Object -First 3)
        AllIssues  = $ranked
        AskSeller  = @($ask | Select-Object -First 5)   # the 5 most important: shown on screen and first in the reports
        AskMore    = @($ask | Select-Object -Skip 5)    # the rest: in the .txt under "More questions" and in the JSON
        NotChecked = $notChecked
    }
}

# The hands-on reminder. The BIOS password stays on it only when the check could not read it (INFO, or no result).
function Get-HandCheckLine {
    $pw = @($script:Results | Where-Object { $_.Name -eq 'BIOS password' })
    $pwRead = $pw.Count -gt 0 -and @($pw | Where-Object { $_.Status -eq 'INFO' }).Count -eq 0
    if ($pwRead) { return 'Still check by hand: keyboard, screen, trackpad, ports, speakers, hinges, fan and charger.' }
    return 'Still check by hand: keyboard, screen, trackpad, ports, speakers, hinges, fan, charger and the BIOS password.'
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
        timingsMs      = $script:Timings
        verdict        = [ordered]@{
            code       = $verdict.Code
            title      = $verdict.Title
            reason     = $verdict.Reason
            topIssues  = @($verdict.TopIssues | ForEach-Object { $_.Name })
            askSeller  = @($verdict.AskSeller)
            askMore    = @($verdict.AskMore)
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
    if ($verdict.AskMore.Count -gt 0) {
        $L.Add(''); $L.Add('More questions:')
        foreach ($q in $verdict.AskMore) { $L.Add("  - $q") }
    }
    if ($verdict.NotChecked.Count -gt 0) {
        $L.Add(''); $L.Add('Could not be checked: ' + (($verdict.NotChecked | ForEach-Object { $_.Name }) -join ', '))
    }
    $L.Add(''); $L.Add('Key facts:')
    foreach ($k in $facts.Keys) { $L.Add(("  {0,-15} {1}" -f $k, $facts[$k])) }
    $L.Add('')
    $L.Add((Get-HandCheckLine))
    # Every check, as the console printed them before (and still does with -Verbose).
    $L.Add(''); $L.Add('ALL RESULTS')
    $lastSec = $null
    foreach ($r in $script:Results) {
        if ($r.Section -ne $lastSec) {
            $lastSec = $r.Section
            $secInfo = $SectionInfo[$r.Section]
            $L.Add(''); $L.Add($(if ($secInfo) { "$($secInfo[0]). $($secInfo[1])".ToUpper() } else { "$($r.Section)".ToUpper() }))
        }
        $tag = if ($r.Kind -eq 'Fact') { '      ' } else { "[$($r.Status)]" }
        $L.Add(("{0} {1,-26} {2}" -f $tag, $r.Name, $r.Value))
        if ($r.Advice) { $L.Add("       $($r.Advice)") }
    }
    $L.Add('')
    $L.Add("Every result is in $reportBase.json; $reportBase.html is the full report with the hands-on checks. This report contains the laptop's serial number - share it carefully.")
    $txt = ($L -join "`r`n") + "`r`n"

    $utf8 = New-Object System.Text.UTF8Encoding $false
    foreach ($dir in @($OutDir, $PSScriptRoot, $env:TEMP)) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
        try {
            $txtPath  = Join-Path $dir "$reportBase.txt"
            $jsonPath = Join-Path $dir "$reportBase.json"
            [IO.File]::WriteAllText($txtPath, $txt, $utf8)
            $htmlPath = $null
            if ($json) {
                [IO.File]::WriteAllText($jsonPath, $json, $utf8)
                $htmlPath = New-HtmlReport $json (Join-Path $dir "$reportBase.html")
            } else { $jsonPath = '(not saved)' }
            return @($txtPath, $jsonPath, $htmlPath)
        } catch {}
    }
    return @()
}

# HTML report: templates\report.html with the results JSON and the two tool pages embedded, so the
# page is one self-contained file that works offline. Returns the path, or $null if it could not be made.
function New-HtmlReport([string]$JsonText, [string]$HtmlPath) {
    try {
        $tplPath = Join-Path $PSScriptRoot 'templates\report.html'
        if (-not (Test-Path -LiteralPath $tplPath)) { Write-Host "   HTML report skipped: templates\report.html not found." -ForegroundColor Yellow; return $null }
        $tpl = [IO.File]::ReadAllText($tplPath, [Text.Encoding]::UTF8)
        $tools = [ordered]@{}
        foreach ($t in 'keyboard', 'screen') {
            $tp = Join-Path $PSScriptRoot "tools\$t-test.html"
            if (Test-Path -LiteralPath $tp) { $tools[$t] = [IO.File]::ReadAllText($tp, [Text.Encoding]::UTF8) }
        }
        # Windows PowerShell's JSON already writes < > & as < etc.; the extra replace guards against
        # a "</script>" ending the data block early if that ever changes.
        $safe = { param($s) ([string]$s).Replace('</', '<\/') }
        $toolsJson = ConvertTo-Json -InputObject $tools -Compress
        $html = $tpl.Replace('__RESULTS_JSON__', (& $safe $JsonText)).Replace('__TOOLS_JSON__', (& $safe $toolsJson))
        [IO.File]::WriteAllText($HtmlPath, $html, (New-Object System.Text.UTF8Encoding $false))
        return $HtmlPath
    } catch {
        Write-Host "   HTML report could not be written: $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
}

# Open the HTML report in the default browser. Through explorer.exe, so the browser starts as the
# signed-in user, not as Administrator (Edge and Chrome warn when they run elevated).
function Open-HtmlReport([string]$HtmlPath) {
    if ($NoOpen -or -not $HtmlPath -or -not (Test-Path -LiteralPath $HtmlPath)) { return }
    try { Start-Process -FilePath "$env:WINDIR\explorer.exe" -ArgumentList "`"$HtmlPath`"" -ErrorAction Stop }
    catch { Write-Host "   Open the report by hand: $HtmlPath" -ForegroundColor Yellow }
}

# ======================================================================================
# Judgement functions. Each takes plain inputs and records its result(s) with Say, so every
# bad path can be tested with made-up data. Reading WMI / the registry happens in the
# sections below (inside try/catch) or in the Get-* functions, never in the Test-* ones.
# ======================================================================================

$AskRelease = "Can you remove it from the company's management and show me it is released, before I pay?"

# Licence channel. Description looks like "Windows(R) Operating System, VOLUME_KMSCLIENT channel";
# ProductKeyChannel like "Volume:GVLK", "Volume:MAK", "OEM:DM", "Retail".
# A KMS client re-activates against the company's KMS server every 180 days at most;
# off that network it drops back to "not activated" when GracePeriodRemaining (minutes) runs out.
function Test-LicenceChannel($lic) {
    $licDesc = [string]$lic.Description; $licKeyCh = [string]$lic.ProductKeyChannel
    $licDays = $null
    if ($lic.GracePeriodRemaining -gt 0) { $licDays = [math]::Floor($lic.GracePeriodRemaining / 1440) }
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

# Autopilot. Microsoft: HKLM\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot holds the downloaded
# profile; CloudAssignedTenantDomain / CloudAssignedTenantId are blank when the device is not registered.
# Windows only writes this when it was set up WITH internet, so blank means "no profile seen", not "free".
function Test-Autopilot([bool]$KeyExists, $Ap) {
    if (-not $KeyExists) {
        Say "Autopilot" "No Autopilot information on this laptop" 'INFO' -Advice "Older Windows, or never set up with internet. A reset with internet is the only full test."
        return
    }
    $apDomain = ([string]$Ap.CloudAssignedTenantDomain).Trim(); $apTenant = ([string]$Ap.CloudAssignedTenantId).Trim()
    if ($apDomain -or $apTenant) {
        Say "Autopilot" "Registered to $(if ($apDomain) { $apDomain } else { "tenant $apTenant" })" -Sev DealBreaker -SellerFix -Identifying `
            -Advice "After a reset, Windows will ask for the company's login and will not let you set it up as your own." `
            -Ask "Has this laptop been released from the company's Autopilot / Intune?"
    } else {
        Say "Autopilot" "No company profile found" 'PASS' -KeepAdvice -Advice "Windows only records this when it was set up with internet; a reset with internet is the final test."
    }
}

# MDM enrolment from HKLM\SOFTWARE\Microsoft\Enrollments\<GUID> (ProviderID, UPN). Not formally documented;
# Intune uses ProviderID "MS DM Server". Every Windows 11 PC has BUILT-IN entries with ProviderIDs
# "Local Authority", "Deploy Authority" and "Cloud Authority": those are not MDM and are ignored.
$BuiltInEnrollmentProviders = @('Local Authority', 'Deploy Authority', 'Cloud Authority')
function Test-MdmEnrollments($Entries) {
    if ($null -eq $Entries) { Say "MDM enrolment (registry)" "Not readable" 'INFO'; return }
    $mdm = @($Entries | Where-Object { ($_.ProviderID -and $BuiltInEnrollmentProviders -notcontains $_.ProviderID) -or $_.UPN })
    if ($mdm.Count -gt 0) {
        $desc = ($mdm | Select-Object -First 3 | ForEach-Object { "$(if ($_.ProviderID) { $_.ProviderID } else { 'unknown provider' })$(if ($_.UPN) { " ($($_.UPN))" })" }) -join '; '
        Say "MDM enrolment (registry)" $desc -Sev DealBreaker -SellerFix -Identifying `
            -Advice "Enrolled in a company's device management (such as Intune): they can control, lock or wipe it remotely." -Ask $AskRelease
    } else {
        Say "MDM enrolment (registry)" "None" 'PASS'
    }
}

# BIOS / setup password state, normalised by Get-BiosPasswordState: Readable, Reason, Set (names), Key.
function Test-BiosPassword($State) {
    if (-not $State.Readable) {
        Say "BIOS password" "Not readable ($($State.Reason))" 'INFO' `
            -Advice "Check by hand: press $($State.Key) at startup - the BIOS must open with NO password prompt."
    } elseif (@($State.Set).Count -gt 0) {
        Say "BIOS password" "Set: $(@($State.Set) -join ', ')" -Sev Major -SellerFix `
            -Advice "A BIOS password blocks BIOS changes (a power-on password blocks starting at all). Only the owner can remove it; makers often refuse without proof of purchase." `
            -Ask "Please remove the BIOS password before I pay"
    } else {
        Say "BIOS password" "None set" 'PASS'
    }
}

# Lenovo_BiosPasswordSettings.PasswordState is a bit field (Lenovo WMI deployment guide: 1 power-on,
# 2 supervisor, 4 hard disk; later guides/community: 8 or 64 system management, 128 certificate instead of supervisor).
function ConvertFrom-LenovoPasswordState([int]$PwState) {
    $names = @()
    if ($PwState -band 1)   { $names += 'Power-on' }
    if ($PwState -band 2)   { $names += 'Supervisor' }
    if ($PwState -band 4)   { $names += 'Hard disk' }
    if ($PwState -band 72)  { $names += 'System management' }
    if ($PwState -band 128) { $names += 'Supervisor certificate' }
    $known = 1 -bor 2 -bor 4 -bor 8 -bor 64 -bor 128
    if ($PwState -band (-bnot $known)) { $names += "Other (code $PwState)" }
    return ,$names
}

function Get-BiosPasswordState([string]$Maker) {
    $st = [pscustomobject]@{ Readable = $false; Reason = ''; Set = @(); Key = 'F10 (HP), F2 (Dell) or F1 (Lenovo)' }
    $denied = if (-not $isAdmin) { 'needs Administrator' } else { 'not available on this model' }
    if ($Maker -match 'HP|Hewlett') {
        $st.Key = 'F10'
        # HP docs: HP_BIOSPassword instances ("Setup Password", "Power-On Password"), IsSet 1 = set, 0 = blank.
        try {
            $pw = @(Get-CimInstance -Namespace root\HP\InstrumentedBIOS -ClassName HP_BIOSPassword -ErrorAction Stop)
            $st.Readable = $pw.Count -gt 0
            $st.Set = @($pw | Where-Object { [int]$_.IsSet -eq 1 } | ForEach-Object { [string]$_.Name })
            if (-not $st.Readable) { $st.Reason = 'not reported' }
        } catch { $st.Reason = $denied }
    } elseif ($Maker -match 'Dell') {
        $st.Key = 'F2'
        # Dell BIOS WMI (2018+ models, no agent needed): PasswordObject, NameId Admin/System, IsPasswordSet 1/0.
        try {
            $pw = @(Get-CimInstance -Namespace root\dcim\sysman\wmisecurity -ClassName PasswordObject -ErrorAction Stop)
            $st.Readable = $pw.Count -gt 0
            $st.Set = @($pw | Where-Object { [int]$_.IsPasswordSet -eq 1 } | ForEach-Object {
                switch ([string]$_.NameId) { 'Admin' { 'Admin (setup)' } 'System' { 'System (power-on)' } default { [string]$_.NameId } } })
        } catch {
            # Older Dells: DCIM_BIOSPassword, only present when Dell Command | Monitor is installed.
            try {
                $pw = @(Get-CimInstance -Namespace root\dcim\sysman -ClassName DCIM_BIOSPassword -ErrorAction Stop)
                $st.Readable = $pw.Count -gt 0
                $st.Set = @($pw | Where-Object { "$($_.IsSet)" -match '^(1|True)$' } | ForEach-Object { [string]$_.AttributeName })
            } catch { $st.Reason = $denied }
        }
    } elseif ($Maker -match 'Lenovo') {
        $st.Key = 'F1 (ThinkPad) or F2'
        try {
            $pw = Get-CimInstance -Namespace root\wmi -ClassName Lenovo_BiosPasswordSettings -ErrorAction Stop | Select-Object -First 1
            if ($pw) { $st.Readable = $true; $st.Set = ConvertFrom-LenovoPasswordState ([int]$pw.PasswordState) } else { $st.Reason = 'not reported' }
        } catch { $st.Reason = $denied }
    } else {
        $st.Reason = 'no BIOS interface for this make'
    }
    return $st
}

# Absolute (Computrace). Researchers (Kaspersky, Black Hat 2014): the BIOS module rewrites autochk.exe, which
# installs the rpcnetp service; that downloads rpcnet. Files rpcnet/rpcnetp .exe/.dll in System32 / SysWOW64.
# Newer agents install under "Absolute Software". The BIOS module state comes from the maker's BIOS WMI.
function Test-Absolute($Services, $Files, $BiosItems) {
    $svc = @($Services); $fil = @($Files); $bio = @($BiosItems)
    $active = @($bio | Where-Object { $_.Name -notmatch 'Permanent' -and $_.Value -match '^\s*(Active|Activated|Enable|Enabled)\s*$' })
    if ($svc.Count -gt 0 -or $fil.Count -gt 0 -or $active.Count -gt 0) {
        $parts = @()
        if ($svc.Count)    { $parts += "service: $($svc -join ', ')" }
        if ($fil.Count)    { $parts += "files: $(($fil | ForEach-Object { Split-Path $_ -Leaf } | Select-Object -Unique) -join ', ')" }
        if ($active.Count) { $parts += "BIOS module: $(($active | ForEach-Object { $_.Value }) -join ', ')" }
        Say "Absolute / Computrace" ($parts -join '; ') -Sev Major -SellerFix `
            -Advice "Anti-theft tracking the owner (often a company) can use to locate, lock or wipe this laptop. The BIOS module reinstalls it after a reset." `
            -Ask "Has this laptop been removed from the Absolute account, and the Absolute agent deactivated?"
    } else {
        $state = @($bio | Where-Object { $_.Name -notmatch 'Permanent' } | ForEach-Object { "$($_.Value)" })
        $biosTxt = if ($state.Count) { " (BIOS module: $($state -join ', '))" } else { '' }
        Say "Absolute / Computrace" "Not found$biosTxt" 'PASS'
    }
}

function Get-AbsoluteBiosItems([string]$Maker) {
    $items = @()
    try {
        if ($Maker -match 'HP|Hewlett') {
            $items = @(Get-CimInstance -Namespace root\HP\InstrumentedBIOS -ClassName HP_BIOSEnumeration -ErrorAction Stop |
                Where-Object { $_.Name -match 'Absolute|Computrace' } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Value = [string]$_.CurrentValue } })
        } elseif ($Maker -match 'Dell') {
            $items = @(Get-CimInstance -Namespace root\dcim\sysman\biosattributes -ClassName EnumerationAttribute -ErrorAction Stop |
                Where-Object { $_.AttributeName -match 'Absolute|Computrace' } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.AttributeName; Value = (@($_.CurrentValue) -join ',') } })
        } elseif ($Maker -match 'Lenovo') {
            # Lenovo_BiosSetting.CurrentSetting is "Name,Value" (optionally followed by ";[help]").
            $items = @(Get-CimInstance -Namespace root\wmi -ClassName Lenovo_BiosSetting -ErrorAction Stop |
                Where-Object { $_.CurrentSetting -match '^(Computrace|Absolute)' } | ForEach-Object {
                    $kv = ([string]$_.CurrentSetting -split ';')[0] -split ','
                    [pscustomobject]@{ Name = $kv[0]; Value = $(if ($kv.Count -gt 1) { $kv[1] } else { '' }) } })
        }
    } catch {}
    return ,$items
}

# Charging. root\wmi BatteryStatus (PowerOnline, Charging, ChargeRate) is undocumented and officially unsupported,
# so the documented Win32_Battery.BatteryStatus (2 = on AC, 3 = full, 6-9 = charging) is the fallback.
function Get-ChargeState {
    $st = [pscustomobject]@{ HasBattery = $false; OnAC = $null; Charging = $null; Pct = $null; RateMw = $null }
    $wb = Get-CimInstance Win32_Battery | Select-Object -First 1
    $bs = $null
    try { $bs = Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop | Select-Object -First 1 } catch {}
    if (-not $wb -and -not $bs) { return $st }
    $st.HasBattery = $true
    if ($wb) { $st.Pct = [int]$wb.EstimatedChargeRemaining }
    if ($bs -and $null -ne $bs.PowerOnline) {
        $st.OnAC = [bool]$bs.PowerOnline
        $st.Charging = [bool]$bs.Charging -or ($bs.ChargeRate -gt 0)
        $st.RateMw = [int]$bs.ChargeRate
    } elseif ($wb) {
        $st.OnAC = $wb.BatteryStatus -in 2, 3, 6, 7, 8, 9
        $st.Charging = $wb.BatteryStatus -in 6, 7, 8, 9
    }
    return $st
}

# Plugged in but not charging. Battery-care modes (HP Battery Care / Adaptive Battery Optimizer,
# Lenovo Conservation mode, Dell "Primarily AC use") stop charging on purpose at about 50-80 %,
# so 50-94 % is Minor ("may be a charge limit") and only below 50 % is Major.
function Test-Charging($St) {
    if (-not $St.HasBattery) { return }
    if ($null -eq $St.OnAC) { Say "Charging" "Not readable" 'INFO'; return }
    if (-not $St.OnAC) { Say "Charging" "Not plugged in - not tested" 'INFO' -Advice "Plug in the charger and check that the battery icon shows charging."; return }
    $pctTxt = if ($null -ne $St.Pct) { "$($St.Pct) %" } else { 'unknown %' }
    $askChg = "Can you show me it charging with this charger? Is the charger original?"
    if ($St.Charging) {
        Say "Charging" "Charging at $pctTxt$(if ($St.RateMw -gt 0) { " ($([math]::Round($St.RateMw / 1000, 1)) W)" })" 'PASS'
    } elseif ($null -ne $St.Pct -and $St.Pct -ge 95) {
        Say "Charging" "Full ($pctTxt), not charging - normal" 'PASS'
    } elseif ($null -ne $St.Pct -and $St.Pct -ge 50) {
        Say "Charging" "Plugged in but not charging at $pctTxt" -Sev Minor -Ask $askChg `
            -Advice "May be a battery-care charge limit (HP Battery Care, Lenovo Conservation mode, Dell Primarily AC). If not, the charger, port or battery is faulty."
    } else {
        Say "Charging" "Plugged in but not charging at $pctTxt" -Sev Major -Ask $askChg `
            -Advice "Plugged in but not charging: the charger, charging port or battery is faulty."
    }
}

# Processor -> rough launch year and Windows 11 support (Microsoft's lists: Intel Core 8th gen+, AMD Ryzen 2000+).
# Anything else (Celeron, Pentium, Athlon, Atom, ARM) is "unknown": check Microsoft's list by hand.
$IntelGenYear = @{ 4 = 2013; 5 = 2015; 6 = 2015; 7 = 2016; 8 = 2018; 9 = 2019; 10 = 2020; 11 = 2021; 12 = 2022; 13 = 2023; 14 = 2024 }
$RyzenSeriesYear = @{ 1 = 2017; 2 = 2018; 3 = 2019; 4 = 2020; 5 = 2021; 6 = 2022; 7 = 2023; 8 = 2024; 9 = 2024 }
function Get-CpuInfo([string]$CpuName) {
    $n = $CpuName -replace '\((R|TM)\)', ''
    $info = [pscustomobject]@{ Label = ''; Year = $null; Win11 = $null }
    if ($n -match 'Core\s+Ultra') {
        $info.Label = 'Intel Core Ultra'; $info.Year = 2024; $info.Win11 = $true
    } elseif ($n -match 'Core\s+[im][3579]-(\d)Y\d\d') {
        $gen = [int]$Matches[1]; $info.Label = "Intel Core ${gen}th gen"; $info.Year = $IntelGenYear[$gen]; $info.Win11 = $gen -ge 8
    } elseif ($n -match 'Core\s+[im][3579]-(\d{3,5})') {
        # 8265U -> 8; 10510U -> 10; 1165G7 -> 11 (4 digits starting with 1 = 10th gen and later); 520M -> 1st gen.
        $num = $Matches[1]
        $gen = if ($num.Length -eq 5 -or ($num.Length -eq 4 -and $num.StartsWith('1'))) { [int]$num.Substring(0, 2) } elseif ($num.Length -eq 3) { 1 } else { [int]$num.Substring(0, 1) }
        $info.Label = "Intel Core $(if ($gen -eq 1) { '1st' } elseif ($gen -eq 2) { '2nd' } elseif ($gen -eq 3) { '3rd' } else { "${gen}th" }) gen"
        $info.Year = $IntelGenYear[$gen]; $info.Win11 = $gen -ge 8
    } elseif ($n -match 'Core\s+[357]\s+\d{3}') {
        $info.Label = 'Intel Core (Series 1)'; $info.Year = 2024; $info.Win11 = $true
    } elseif ($n -match 'Ryzen\s+AI') {
        $info.Label = 'AMD Ryzen AI'; $info.Year = 2024; $info.Win11 = $true
    } elseif ($n -match 'Ryzen\s+(?:Threadripper\s+)?\d?\s*(?:PRO\s+)?(\d)\d{3}') {
        $ser = [int]$Matches[1]; $info.Label = "AMD Ryzen ${ser}000 series"; $info.Year = $RyzenSeriesYear[$ser]; $info.Win11 = $ser -ge 2
    } else {
        $info.Label = ($n -replace '\s+', ' ').Trim()
    }
    return $info
}

# Windows 10 only: one decision line. Support: Windows 10 ended 14 Oct 2025; consumer Extended Security
# Updates (ESU) were extended in June 2026 to 12 Oct 2027. Update $Win10EsuEnd if Microsoft moves it again.
$Win10EsuEnd = [datetime]'2027-10-12'
# Consumer ESU covers only Home, Pro, Pro Education and Pro for Workstations (Microsoft's consumer ESU page),
# and only if the owner enrols. Enterprise / Education get updates only through a company's paid ESU licence.
# LTSC/LTSB editions have their own lifecycle dates.
function Get-Win10UpdateChannel([string]$Caption) {
    if ($Caption -match 'LTSC|LTSB') { return 'LTSC' }
    if ($Caption -match 'Pro Education|Workstation') { return 'Consumer' }
    if ($Caption -match 'Enterprise|Education') { return 'Commercial' }
    if ($Caption -match 'Home|Pro') { return 'Consumer' }
    return 'Unknown'
}

function Test-Windows10($CpuInfo, [string]$TpmSpec, [bool]$TpmReadable, $Uefi, [int]$RamGB, [int]$DiskGB, [datetime]$Now, [string]$Caption) {
    $channel = Get-Win10UpdateChannel $Caption
    $edName  = if ($Caption -match 'IoT Enterprise') { 'IoT Enterprise' } elseif ($Caption -match 'Enterprise') { 'Enterprise' } elseif ($Caption -match 'Education') { 'Education' } else { '' }
    $esuOpen = $Now -lt $Win10EsuEnd
    $support = if (-not $esuOpen) { "no more security updates" }
               elseif ($channel -eq 'Consumer') { "security updates only if the owner enrols in Extended Security Updates, until 12 Oct 2027" }
               elseif ($channel -eq 'Commercial') { "no free security updates for the $edName edition" }
               elseif ($channel -eq 'LTSC') { "security updates until its own LTSC end date" }
               else { "security updates only through Extended Security Updates, until 12 Oct 2027" }

    # Fact line: where this copy of Windows 10 gets its security updates.
    if (-not $esuOpen) {
        Say "Windows 10 updates" "Ended 12 Oct 2027"
    } elseif ($channel -eq 'Consumer') {
        Say "Windows 10 updates" "Only if enrolled in Extended Security Updates (until 12 Oct 2027)" `
            -Advice "Home and Pro get security updates only through the free consumer Extended Security Updates, and only once the owner enrols. If it is not enrolled, you can enrol it yourself in Settings > Windows Update." `
            -Ask "Is this laptop enrolled in Windows 10 Extended Security Updates?"
    } elseif ($channel -eq 'Commercial') {
        Say "Windows 10 updates" "Windows 10 $($edName): not covered by free consumer updates" -Sev Minor -SellerFix `
            -Advice "Consumer Extended Security Updates cover only Home, Pro, Pro Education and Workstations. $edName gets updates only through a company's paid licence, which does not come with the laptop. Reinstalling Windows as Pro (most business laptops have a Pro licence in the BIOS) fixes this." `
            -Ask "Can you reinstall Windows as Pro, with the laptop's own licence?"
    } elseif ($channel -eq 'LTSC') {
        Say "Windows 10 updates" "Windows 10 LTSC: own support dates, not covered by consumer updates" `
            -Advice "LTSC editions follow their own end-of-support dates (Microsoft's lifecycle pages). It is a company edition: check the activation line above."
    } else {
        Say "Windows 10 updates" "Edition not recognised ($Caption)" 'INFO'
    }

    $fixes = @()
    if ($TpmReadable -and $TpmSpec -notmatch '^2\.0') { $fixes += "switch on the firmware TPM (Intel PTT / AMD fTPM) in the BIOS" }
    if ($Uefi -eq $false) { $fixes += "switch the BIOS to UEFI mode (the disk must be converted with MBR2GPT)" }
    if ($RamGB -gt 0 -and $RamGB -lt 4) { $fixes += "add RAM (4 GB needed)" }
    if ($DiskGB -gt 0 -and $DiskGB -lt 64) { $fixes += "fit a bigger drive (64 GB needed)" }
    if ($CpuInfo.Win11 -eq $true) {
        Say "Windows 11" "Can upgrade to Windows 11$(if ($fixes.Count) { ' after changes' })" -Sev Minor -SellerFix `
            -Advice "Runs Windows 10 ($support). The free Windows 11 upgrade supports this processor$(if ($fixes.Count) { '; first ' + ($fixes -join ', ') })." `
            -Ask "Can you upgrade it to Windows 11 before I buy?"
    } elseif ($CpuInfo.Win11 -eq $false) {
        $stuckValue = if (-not $esuOpen) { "Stuck on Windows 10, no more security updates" }
                      elseif ($channel -eq 'Commercial') { "Stuck on Windows 10, no free security updates ($edName)" }
                      elseif ($channel -eq 'LTSC') { "Stuck on Windows 10 LTSC (check its end-of-support date)" }
                      else { "Stuck on Windows 10, no security updates after 12 Oct 2027" }
        Say "Windows 11" $stuckValue -Sev Major `
            -Advice "The processor ($($CpuInfo.Label)) is too old for Windows 11. Windows 10 has $support; after that it is unsafe online." `
            -Ask "Will you lower the price, as it cannot run Windows 11?"
    } else {
        Say "Windows 11" "Upgrade unclear for this processor" -Sev Minor `
            -Advice "Could not tell whether Windows 11 supports '$($CpuInfo.Label)': check Microsoft's supported-processor list. Windows 10 has $support."
    }
}

# Original Windows install date. Win32_OperatingSystem.InstallDate is reset by every feature update; earlier
# dates survive in HKLM\SYSTEM\Setup\Source OS (Updated on ...)\InstallDate (Unix time; widely used, not documented).
function Get-InstallDates($OsInstall) {
    $dates = @(); if ($OsInstall) { $dates += [datetime]$OsInstall }
    try {
        Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\Setup' -ErrorAction Stop | Where-Object { $_.PSChildName -like 'Source OS*' } | ForEach-Object {
            $v = (Get-ItemProperty -LiteralPath $_.PSPath).InstallDate
            if ($v) { $dates += [DateTimeOffset]::FromUnixTimeSeconds([int64]$v).LocalDateTime }
        }
    } catch {}
    $first = $null; if ($dates.Count) { $first = ($dates | Sort-Object | Select-Object -First 1) }
    return [pscustomobject]@{ First = $first; Last = $OsInstall }
}

function Format-Ago([int]$Days) {
    $unit, $n = if ($Days -lt 14) { 'day', $Days } elseif ($Days -lt 60) { 'week', [math]::Round($Days / 7) } elseif ($Days -lt 730) { 'month', [math]::Round($Days / 30.4) } else { 'year', [math]::Round($Days / 365.25) }
    return "$n $unit$(if ($n -ne 1) { 's' })"
}

# One plain-English line. The BIOS date is the date of the LAST BIOS UPDATE, not the machine's age,
# so the age comes from the processor's launch year.
# The CPU launch year is the EARLIEST the laptop can be from, not its age.
# Power-on hours are doubted when they are implausible: very few minutes per power-on, or very few hours
# for a laptop whose processor is 4+ years old. On an unbranded drive the readings are called unreliable.
function Get-PohDoubt($PohHours, $PowerCycles, $CpuYear, [int]$NowYear, [bool]$Unbranded) {
    $why = $null; $branded = ''
    if ($PowerCycles -ge 20 -and $PohHours -lt ($PowerCycles * 0.5)) {
        $why = "only about $([math]::Round(60 * $PohHours / $PowerCycles)) minutes per power-on over $PowerCycles power-ons"
        $branded = 'unusual, the drive may report hours wrongly'
    } elseif ($CpuYear -and ($NowYear - $CpuYear) -ge 4 -and $PohHours -lt 200) {
        $why = "very low for a laptop from $CpuYear or later"
        $branded = 'the drive was probably replaced, or it reports hours wrongly'
    }
    if (-not $why) { return $null }
    if ($Unbranded) { return "${why}: unreliable, unbranded drives often report wrong values" }
    return "${why}: $branded"
}

function Get-AgeLine($CpuInfo, $FirstInstall, $LastInstall, $PohHours, $BiosDate, [datetime]$Now, $PowerCycles, [bool]$Unbranded) {
    $parts = @()
    if ($CpuInfo.Year) { $parts += "From about $($CpuInfo.Year) or later (CPU launch year: $($CpuInfo.Label))" }
    if ($LastInstall) {
        $firstDays = [int]($Now - $FirstInstall).TotalDays; $lastDays = [int]($Now - $LastInstall).TotalDays
        $txt = if ($FirstInstall -lt $LastInstall.AddDays(-2)) { "Windows first installed $(Format-Ago $firstDays) ago, last big update $(Format-Ago $lastDays) ago" } else { "Windows installed $(Format-Ago $firstDays) ago" }
        if ($firstDays -lt 30) { $txt += " (normal for a refurbished laptop; the crash log only covers those $(Format-Ago $firstDays))" }
        elseif ($firstDays -lt 365) { $txt += " (normal for a refurbished laptop)" }
        $parts += $txt
    }
    if ($PohHours -gt 0) {
        $pohTxt = "the drive reports $PohHours hours switched on (about $(Format-Ago ([math]::Max(1, [int]($PohHours / 8)))) of 8-hour use)"
        $doubt = Get-PohDoubt $PohHours $PowerCycles $CpuInfo.Year $Now.Year $Unbranded
        if ($doubt) { $pohTxt += " - $doubt" }
        $parts += $pohTxt
    }
    if ($BiosDate) { $parts += "BIOS last updated $(([datetime]$BiosDate).ToString('yyyy-MM'))" }
    $line = $parts -join '; '
    if ($line) { $line = $line.Substring(0, 1).ToUpper() + $line.Substring(1) + '.' }
    return $line
}

# No-name drive. SATA drives carry no vendor field: Windows copies the model's first word into VEN_ of the
# disk's PNPDeviceID (this laptop: "SSD 256GB" -> VEN_SSD&PROD_256GB). NVMe disks always show VEN_NVME, so for
# them only the model name counts. Returns why the drive looks unbranded, or $null.
function Get-UnbrandedDriveReason([string]$Model, [string]$PnpId) {
    $genericWord = '^(SSD|HDD|SATA\d?|SATAIII|NVME|PCIE|M\.?2|2280|2\.5"?|GENERIC|SOLID|STATE|DISK|DRIVE|DEVICE|\d+(\.\d+)?(GB|TB|G|T)?)$'
    $words = @($Model.ToUpper() -split '[\s_\-]+' | Where-Object { $_ })
    if ($words.Count -gt 0 -and @($words | Where-Object { $_ -notmatch $genericWord }).Count -eq 0) { return "model name '$($Model.Trim())' has no brand" }
    if ($PnpId -match 'VEN_([^&]*)&') {
        $ven = $Matches[1]
        if ($ven -match '^(SSD|SATA\d?|SATAIII|GENERIC|\d+(\.\d+)?(GB|TB|G|T))$') { return "vendor ID '$ven' is generic" }
    }
    return $null
}

# RAM upgrade room. Win32_PhysicalMemoryArray.MemoryDevices (slot count) is often wrong on laptops.
# LPDDR memory (SMBIOSMemoryType 27-30, 35) is always soldered; so is RAM whose locator says on-board.
function Test-RamSlots($Modules, [int]$Slots) {
    $mods = @($Modules)
    if ($mods.Count -eq 0) { Say "RAM upgrade" "Not readable" 'INFO'; return }
    $soldered = @($mods | Where-Object { $_.SMBIOSMemoryType -in 27, 28, 29, 30, 35 -or [string]$_.DeviceLocator -match 'onboard|on board|soldered|memory down' })
    if ($soldered.Count -eq $mods.Count) {
        Say "RAM upgrade" "Soldered to the board (cannot be upgraded)" -Advice "Make sure the amount of RAM is enough for you now."
        return
    }
    $solderedTxt = if ($soldered.Count) { "; $([math]::Round(($soldered | Measure-Object Capacity -Sum).Sum / 1GB)) GB is soldered" } else { '' }
    if ($Slots -lt $mods.Count -or $Slots -le 0) {
        Say "RAM upgrade" "Slot count looks wrong ($Slots reported for $($mods.Count) module(s))$solderedTxt" -Advice "Some RAM may be soldered. Check the specifications for this model before planning an upgrade."
    } elseif ($Slots - $mods.Count -le 0) {
        Say "RAM upgrade" "No free slot$solderedTxt" -Advice "Upgrading means replacing a stick, not adding one."
    } else {
        Say "RAM upgrade" "$($Slots - $mods.Count) free slot(s)$solderedTxt"
    }
}

# -FromJson: rebuild the HTML report from saved results, without running any check.
if ($FromJson) {
    $fjExit = 1
    try {
        $fjPath = (Resolve-Path -LiteralPath $FromJson -ErrorAction Stop).Path
        $fjText = [IO.File]::ReadAllText($fjPath, [Text.Encoding]::UTF8)
        $fjData = $fjText | ConvertFrom-Json -ErrorAction Stop
        if (-not $fjData.results) { throw "no 'results' in this file" }
        $fjDir = if ($OutDir -and (Test-Path -LiteralPath $OutDir)) { $OutDir } else { Split-Path -Parent $fjPath }
        $fjHtml = New-HtmlReport $fjText (Join-Path $fjDir ([IO.Path]::GetFileNameWithoutExtension($fjPath) + '.html'))
        if ($fjHtml) {
            Write-Host "HTML report: $fjHtml" -ForegroundColor Green
            Open-HtmlReport $fjHtml
            $fjExit = 0
        }
    } catch {
        Write-Host "Could not build the HTML report from '$FromJson': $($_.Exception.Message)" -ForegroundColor Yellow
    }
    exit $fjExit
}

Write-Host "USED LAPTOP CHECK v$ScriptVersion  -  $(Get-Date -Format 'yyyy-MM-dd HH:mm')  -  Admin: $isAdmin" -ForegroundColor Cyan
if (-not $isAdmin) {
    # The checks that came back "Needs Administrator" in a non-elevated test run (HP EliteBook 830 G6, Windows 11).
    # The SATA SMART table was readable there without Administrator, but that differs between laptops.
    Write-Host "Not Administrator: skipping drive wear and power-on hours, BitLocker, TPM, Secure Boot, BIOS password" -ForegroundColor Yellow
    Write-Host "and crash history (event logs). On some laptops the drive's SMART table is missing too." -ForegroundColor Yellow
}
if (-not $script:VerboseOut) { Write-Host "" }

# Everything below runs inside try/finally, so the verdict and the report files are written even if
# something unexpected stops the run (or the user presses Ctrl+C).
try {

# ---------- 1. Identity ----------
Header "1. IDENTITY (compare with the ad and the sticker on the bottom)" 'Identity'
$cs = $null; $cpu = $null; $os = $null; $ramGB = 0; $installDates = $null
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
    # The BIOS date is the last BIOS update, not the machine's age; the CPU launch year is the earliest it can be from.
    $biosCpuYear = $null; try { $biosCpuYear = (Get-CpuInfo ([string]$cpu.Name)).Year } catch {}
    Say "BIOS"          "$($bios.SMBIOSBIOSVersion), last BIOS update $(if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') } else { 'unknown' })$(if ($biosCpuYear) { "  (laptop from about $biosCpuYear or later, CPU launch year)" })"
    Say "CPU"           "$(([string]$cpu.Name).Trim())  ($($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads)"
    $ram   = @(Get-CimInstance Win32_PhysicalMemory)
    $ramGB = [math]::Round(($ram | Measure-Object Capacity -Sum).Sum / 1GB)
    $slots = (Get-CimInstance Win32_PhysicalMemoryArray | Measure-Object MemoryDevices -Sum).Sum
    Say "RAM" "$ramGB GB in $($ram.Count) of $slots slot(s)$(if ($ram.Count -gt 0) { ", $($ram[0].Speed) MHz" })"
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try { Test-RamSlots $ram ([int]$slots) } catch { Say "RAM upgrade" "Not readable" 'INFO' }
    Save-Timing 'RAM slots' $t0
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
    # InstallDate resets on every feature update; the original date comes from the Source OS keys (same as the age line).
    try { $installDates = Get-InstallDates $os.InstallDate } catch {}
    $winInstTxt = if (-not $os.InstallDate) { 'installed unknown' }
                  elseif ($installDates -and $installDates.First -and $installDates.First -lt $os.InstallDate.AddDays(-2)) { "first installed $($installDates.First.ToString('yyyy-MM-dd')), last major update $($os.InstallDate.ToString('yyyy-MM-dd'))" }
                  else { "installed $($os.InstallDate.ToString('yyyy-MM-dd'))" }
    Say "Windows" "$($os.Caption) build $($os.BuildNumber), $winInstTxt"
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

        Test-LicenceChannel $lic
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

    # Plugged in but not charging? Re-read once after 2 s in case the charger was only just connected.
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try {
        $chg = Get-ChargeState
        if ($chg.HasBattery -and $chg.OnAC -and -not $chg.Charging -and $chg.Pct -lt 95) {
            Start-Sleep -Seconds 2
            $chg2 = Get-ChargeState
            if ($chg2.Charging -or -not $chg2.OnAC) { $chg = $chg2 }
        }
        Test-Charging $chg
    } catch { Say "Charging" "Not readable" 'INFO' }
    Save-Timing 'Charging' $t0
} catch { SectionFailed $_ }

# ---------- 4. Storage ----------
Header "4. STORAGE" 'Storage'
$disks = @()
try {
    $askDrive = "Will you replace the drive before the sale?"
    try { $disks = @(Get-PhysicalDisk -ErrorAction Stop | Where-Object { $_.BusType -ne 'USB' }) } catch {}
    if ($disks.Count -eq 0) { Say "Drive" "Drive details not readable" 'INFO' }
    $diskDrives = @(); try { $diskDrives = @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop) } catch {}
    foreach ($pd in $disks) {
        Say "Drive" "$($pd.FriendlyName)  $([math]::Round($pd.Size/1GB)) GB  $($pd.MediaType)  $($pd.BusType)"
        $t0 = $runTimer.Elapsed.TotalMilliseconds
        try {
            $ddPnp = [string](@($diskDrives | Where-Object { "$($_.Index)" -eq "$($pd.DeviceId)" }) | Select-Object -First 1).PNPDeviceID
            $unbrandedWhy = Get-UnbrandedDriveReason ([string]$pd.FriendlyName) $ddPnp
            if ($unbrandedWhy) {
                $script:DriveUnbranded = $true
                Say "Drive brand" "Unbranded replacement drive: its health readings may not be trustworthy" -Sev Minor `
                    -Advice "The $unbrandedWhy. No-name drives often report wrong SMART values (hours, wear, temperature), so the PASS lines for this drive prove little." `
                    -Ask "Was the drive replaced, and is there a warranty on it?"
            }
        } catch { Say "Drive brand" "Not readable" 'INFO' }
        Save-Timing 'Drive brand' $t0
        if ($pd.HealthStatus -eq 'Healthy') { Say "Windows health" $pd.HealthStatus 'PASS' }
        elseif ($pd.HealthStatus -in 'Warning', 'Unhealthy') {
            Say "Windows health" $pd.HealthStatus -Sev DealBreaker -Advice "Windows itself reports this drive as unhealthy: it may fail soon and lose data." -Ask $askDrive
        } else { Say "Windows health" "Not reported ($($pd.HealthStatus))" 'INFO' }
        if ($pd.MediaType -eq 'HDD') {
            Say "Drive type" "Spinning hard drive" -Sev Minor -Advice "Hard disks are slow and fragile compared with an SSD. Budget for an SSD upgrade."
        }
        $rc = $pd | Get-StorageReliabilityCounter
        if ($rc) {
            if ($null -ne $rc.PowerOnHours) {
                Say "Power-on hours" "$($rc.PowerOnHours) h  (~$([math]::Round($rc.PowerOnHours/24)) days)"
                if ($null -eq $script:PohHours) { $script:PohHours = [int64]$rc.PowerOnHours }   # for the age line
            }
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
    Write-Detail ""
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
                    9   { $judged = $false; $shown = "$rawv h (~$([math]::Round($rawv/24)) days)"; if ($null -eq $script:PohHours) { $script:PohHours = [int64]$rawv } }
                    194 { $judged = $false; $shown = "$($rawv -band 0xFF) C" }
                    12  { $judged = $false; if ($null -eq $script:PowerCycles) { $script:PowerCycles = [int64]$rawv } }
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
Write-Detail ""
if ($SkipSpeedTest) {
    Note "Disk speed test skipped (-SkipSpeedTest)."
} else {
    # Two short write-through passes (at most 128 MB and ~4.5 s each, under 10 s in total), best one counts.
    # Write-through sends every 4 MB block to the drive instead of the RAM cache, and best-of-2 smooths out
    # a pass slowed by antivirus or background activity (measured on a SATA SSD: 132-218 MB/s with the old
    # single buffered 256 MB pass, 242-262 MB/s this way).
    Note "Disk speed test: two short write passes to a temp file (deleted afterwards)..."
    Write-SectionProgress "running disk speed test"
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

    # Autopilot: the biggest trap with ex-company laptops (after a reset it asks for the company login).
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try {
        $apKey = 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot'
        $apExists = Test-Path -LiteralPath $apKey
        $apProps = $null
        if ($apExists) { $apProps = Get-ItemProperty -LiteralPath $apKey }
        Test-Autopilot $apExists $apProps
    } catch { Say "Autopilot" "Not readable" 'INFO' }
    Save-Timing 'Autopilot' $t0

    # MDM enrolment from the registry: dsregcmd's MdmUrl only shows up in some join states.
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try {
        $enrKey = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
        $enrEntries = $null
        if (Test-Path -LiteralPath $enrKey) {
            $enrEntries = @(Get-ChildItem -LiteralPath $enrKey | ForEach-Object {
                $p = Get-ItemProperty -LiteralPath $_.PSPath
                [pscustomobject]@{ Key = $_.PSChildName; ProviderID = ([string]$p.ProviderID).Trim(); UPN = ([string]$p.UPN).Trim() }
            })
        }
        Test-MdmEnrollments $enrEntries
    } catch { Say "MDM enrolment (registry)" "Not readable" 'INFO' }
    Save-Timing 'MDM registry' $t0

    # Absolute / Computrace has its own check below, so it is not in this list.
    $mgmtPat = 'TeamViewer|AnyDesk|Intune|CrowdStrike|Sophos|SentinelOne|ManageEngine|Kaseya|ConnectWise|ScreenConnect|Splashtop|LogMeIn|Citrix|Zscaler|Forcepoint|Carbon Black|Tanium'
    $mgmt = @(Get-Service | Where-Object { $_.DisplayName -match $mgmtPat -or $_.Name -match $mgmtPat })
    $mgmtNames = ($mgmt | Select-Object -First 4 | ForEach-Object { $_.DisplayName }) -join '; '
    Say "Management/remote sw" $(if ($mgmt.Count -gt 0) { $mgmtNames } else { 'None found' }) 'PASS' -Sev $(if ($mgmt.Count -gt 0) { 'Major' }) -SellerFix `
        -Advice "Company or remote-control software is installed: someone else may be able to watch, control or lock this laptop." `
        -Ask "Can you uninstall the remote-control / management software (or reset Windows) before I pay?"

    # Absolute / Computrace: services, files and the BIOS persistence module.
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try {
        # Get-Service, not Win32_Service: listing every service's path through CIM took ~1.9 s.
        $absSvc = @(Get-Service | Where-Object { $_.Name -match '^rpcnetp?$' -or $_.DisplayName -match 'Absolute|Computrace' } |
            ForEach-Object { "$($_.Name) ($($_.Status))" })
        $absFiles = @(foreach ($d in "$env:windir\System32", "$env:windir\SysWOW64") {
            foreach ($fn in 'rpcnet.exe', 'rpcnetp.exe', 'rpcnet.dll', 'rpcnetp.dll') { $fp = Join-Path $d $fn; if (Test-Path -LiteralPath $fp) { $fp } }
        })
        # Newer Absolute agents install under "Absolute Software".
        $absFiles += @(foreach ($pf in $env:ProgramFiles, ${env:ProgramFiles(x86)}) {
            if ($pf) { $fp = Join-Path $pf 'Absolute Software'; if (Test-Path -LiteralPath $fp) { $fp } }
        })
        Test-Absolute $absSvc $absFiles (Get-AbsoluteBiosItems ([string]$cs.Manufacturer))
    } catch { Say "Absolute / Computrace" "Not readable" 'INFO' }
    Save-Timing 'Absolute' $t0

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

    # BIOS / setup password through the maker's BIOS WMI (read-only). Not readable -> INFO with the "press F10/F2" advice.
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try { Test-BiosPassword (Get-BiosPasswordState ([string]$cs.Manufacturer)) }
    catch { Say "BIOS password" "Not readable" 'INFO' -Advice "Check by hand: press F10 (HP), F2 (Dell) or F1 (Lenovo) at startup - the BIOS must open with NO password prompt." }
    Save-Timing 'BIOS password' $t0
} catch { SectionFailed $_ }

# ---------- 6. Stability history ----------
Header "6. STABILITY HISTORY (last 30 days of Windows logs)" 'Stability'
# Age sanity: processor generation, original Windows install, drive power-on hours, BIOS update date.
$t0 = $runTimer.Elapsed.TotalMilliseconds
try {
    if (-not $installDates) { $installDates = Get-InstallDates $os.InstallDate }
    $ageLine = Get-AgeLine (Get-CpuInfo ([string]$cpu.Name)) $installDates.First $installDates.Last $script:PohHours $bios.ReleaseDate (Get-Date) $script:PowerCycles $script:DriveUnbranded
    if ($ageLine) { Say "Age" $ageLine } else { Say "Age" "Not enough information" 'INFO' }
} catch { Say "Age" "Not readable" 'INFO' }
Save-Timing 'Age' $t0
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

# ---------- 7b. Windows 10 support and Windows 11 upgrade (only on Windows 10) ----------
# The details are shown as plain facts; ONE line (Test-Windows10) decides:
# "Can upgrade to Windows 11" (Minor) or "Stuck on Windows 10" (Major), from the processor, TPM, UEFI, RAM and storage.
if ($os -and [int]$os.BuildNumber -lt 22000) {
    Header "7b. WINDOWS 10 - CAN IT MOVE TO WINDOWS 11?" 'Windows 11 readiness'
    $t0 = $runTimer.Elapsed.TotalMilliseconds
    try {
        $cpuInfo = Get-CpuInfo ([string]$cpu.Name)
        Say "Processor family" $(if ($null -eq $cpuInfo.Win11) { "$($cpuInfo.Label) (not on the simple Intel 8th gen+ / Ryzen 2000+ rule)" } else { "$($cpuInfo.Label) ($(if ($cpuInfo.Win11) { 'supported' } else { 'too old' }) for Windows 11)" })
        $t2 = Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm
        $spec = if ($t2) { [string]$t2.SpecVersion } else { '' }
        $tpmReadable = [bool]$t2 -or $isAdmin
        Say "TPM" $(if ($spec) { "Version $spec" } elseif ($tpmReadable) { 'None found (may be switched off in the BIOS)' } else { 'Not readable without Administrator' })
        Say "Boot mode" $(if ($null -eq $uefi) { 'Not readable without Administrator' } elseif ($uefi) { "UEFI (Secure Boot $(if ($sb) { 'on' } else { 'off' }))" } else { 'Legacy BIOS' })
        $diskGB = [int][math]::Round(((Get-PhysicalDisk | Where-Object { $_.BusType -ne 'USB' } | Measure-Object Size -Maximum).Maximum) / 1GB)
        Test-Windows10 $cpuInfo $spec $tpmReadable $uefi ([int]$ramGB) $diskGB (Get-Date) ([string]$os.Caption)
    } catch { SectionFailed $_ }
    Save-Timing 'Windows 10 decision' $t0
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
        Write-SectionProgress "running 0/$stressSec s"

        $sw = [Diagnostics.Stopwatch]::StartNew()
        for ($next = 2; $next -le $stressSec; $next += 2) {
            $wait = $next - $sw.Elapsed.TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
            elseif ($wait -lt -2) { continue }   # running late: skip this slot instead of bunching samples
            $smp = Get-StressSample
            if ($smp.Clock) { $clocks += $smp.Clock }
            if ($smp.Temp -gt $maxT) { $maxT = $smp.Temp }
            $smpTemp = if ($smp.Temp) { "$($smp.Temp) C" } else { 'n/a' }
            Write-Detail ("   {0,3}s  load {1,3}%  clock {2} MHz  temp {3}" -f $next, $smp.Load, $smp.Clock, $smpTemp)
            Write-SectionProgress ("running {0}/{1} s  {2} MHz  {3}" -f $next, $stressSec, $smp.Clock, $smpTemp)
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
# In the HTML report (templates\report.html), with the keyboard and screen tests built in.

} finally {
    # ---------- Cleanup FIRST: nothing here writes output, so it runs even while Ctrl+C is stopping the script ----------
    Stop-StressTest
    Remove-TempFiles

    # ---------- Verdict + reports (always, even after an error or Ctrl+C) ----------
    $runTimer.Stop()
    $verdict = Get-Verdict
    Header "VERDICT" 'Verdict'
    $vColor = switch ($verdict.Code) { 'walk-away' { 'Red' } 'seller-fix' { 'Magenta' } 'haggle' { 'Yellow' } default { 'Green' } }
    if (-not $script:VerboseOut) {
        # Short ending: the verdict, the top 3 issues and where the report is. Everything else is in the report.
        Write-Host ""
        Write-Host "  VERDICT: $($verdict.Title.ToUpper())" -ForegroundColor $vColor
        Write-Host "  $($verdict.Reason)" -ForegroundColor $vColor
        $i = 0
        foreach ($r in $verdict.TopIssues) {
            $i++
            Write-Host ("    {0}. [{1}] {2}: {3}" -f $i, $r.Status, $r.Name, $r.Value) -ForegroundColor $(if ($r.Status -eq 'FAIL') { 'Red' } else { 'Yellow' })
        }
        if ($verdict.AllIssues.Count -gt 3) { Write-Host "    ...and $($verdict.AllIssues.Count - 3) more in the report." -ForegroundColor DarkGray }
        $saved = @(Save-Reports $verdict)
        Write-Host ""
        if ($saved.Count -gt 0) {
            $mainReport = if ($saved[2]) { $saved[2] } else { $saved[0] }
            Write-Host "  Report: $mainReport" -ForegroundColor White
            Write-Host "  (the .txt and .json are in the same folder; all three contain the serial number)" -ForegroundColor DarkGray
            if ($saved[2] -and -not $NoOpen) { Write-Host "  Opening the report in the browser: do the hands-on checks there." -ForegroundColor Cyan }
        } else {
            Write-Host "  Could not save the report files (no writable folder)." -ForegroundColor Yellow
        }
    } else {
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
        if ($verdict.AskMore.Count -gt 0) { Write-Host "     ...and $($verdict.AskMore.Count) more question(s) (see the report)." -ForegroundColor DarkGray }
    }
    if ($verdict.NotChecked.Count -gt 0) {
        Write-Host ""
        Write-Host ("   Could not be checked: " + (($verdict.NotChecked | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Gray
    }
    Write-Host ""
    Write-Host "   $(Get-HandCheckLine)" -ForegroundColor Cyan
    Write-Host "   Before paying: get a receipt with the serial number, and the warranty in writing." -ForegroundColor Cyan
    Write-Host "   Total time: $(Format-Elapsed $runTimer.Elapsed)" -ForegroundColor DarkGray
    $saved = @(Save-Reports $verdict)
    if ($saved.Count -gt 0) {
        Write-Host "   Report saved: $($saved[0])" -ForegroundColor DarkGray
        Write-Host "   All results:  $($saved[1])" -ForegroundColor DarkGray
        if ($saved[2]) { Write-Host "   Web report:   $($saved[2])$(if (-not $NoOpen) { '  (opening in the browser)' })" -ForegroundColor DarkGray }
        Write-Host "   (They contain the laptop's serial number - share them carefully.)" -ForegroundColor DarkGray
    } else {
        Write-Host "   Could not save the report files (no writable folder)." -ForegroundColor Yellow
    }
    }   # end of the -Verbose ending
}

Write-Host ""
if ($script:VerboseOut) { Write-Host "Check finished. Scroll up to read the results." -ForegroundColor Green }
# The web report (verdict, hands-on checks, save button) opens in the default browser.
if ($saved -and $saved.Count -ge 3) { Open-HtmlReport $saved[2] }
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
