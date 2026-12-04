# UsedLaptopCheck: rules for Claude

- Purpose: a buyer runs this from a USB stick on a second-hand laptop IN A SHOP, before paying. Time and attention are short. Minimise questions, minimise runtime, make the verdict obvious.
- Target: Windows 10 and 11, built-in Windows PowerShell 5.1 only. No modules, no installs, no internet, no admin-only assumptions (degrade gracefully when not elevated).
- Read-only: never change settings, registry, BIOS, drivers or files on the laptop. The only writes allowed are the report files, and temporary files in %TEMP% that the script creates itself and always deletes in a finally block, even on error (currently the powercfg battery XML and the speed-test file).
- Everything stays in one folder that works when copied to a USB stick: relative paths only, no build step. The HTML report must be one self-contained file that opens offline (no CDNs, no external fonts). It is built from templates/report.html; its verdict rule (combineVerdict) mirrors Get-Verdict in the script, so change both together.
- Encoding: PowerShell 5.1 misreads UTF-8 without BOM. Keep .ps1 files ASCII-only, or save them as UTF-8 with BOM. Put any non-ASCII symbols in the HTML only.
- "Unknown / not supported on this laptop" is INFO, never WARN or FAIL. Only real problems should move the verdict.
- Every check must be wrapped so one failing WMI/CIM call never stops the run.
- PowerShell variable names are case-insensitive, so never reuse a parameter name ($Full, $Yes, $OutDir, $NoElevate, $SkipStress, $SkipSpeedTest, $SkipManual, $FromJson, $NoOpen, $LaunchedElevated) as a working variable. Prefix working variables by section, e.g. $batFull, $diskSize.
- Reports contain serial numbers: keep report-* files out of git.
