# Used Laptop Check

A free, read-only health check for second-hand and refurbished Windows laptops. Run it from a USB stick at the seller's place, before you pay. It tells you in plain words (Good, Haggle, Seller must fix, Deal-breaker) whether the battery, drive, and hardware are healthy, and whether the laptop is still locked to a company, and ends with a clear verdict and the questions to ask the seller.

It runs hands-off: the only thing you do is approve the Windows admin prompt. A normal run takes about one minute (about two with `-Full`).

It installs nothing and changes no settings. The only things it writes are three report files next to the script, and two temporary files in `%TEMP%` (the battery report and a file of up to 128 MB for the disk speed test), which it always deletes afterwards.

## What it checks

1. **Identity.** Make, model, serial number, CPU, RAM (free slots, or soldered to the board), graphics, screen, Windows edition.
2. **Windows activation.** Whether Windows is activated, and how: a company volume (KMS) licence stops working within about 6 months off the company network, and a MAK licence may not be transferable.
3. **Battery.** Health as a percentage of design capacity, cycle count, battery model, and whether it actually charges on the charger.
4. **Storage.** Windows health, power-on hours, wear, temperature, and the full SMART table on SATA drives (reallocated, pending and uncorrectable sectors, CRC errors, "drive predicts failure"). Disk write-speed test (a few seconds), judged against the drive type: NVMe, SATA SSD or hard disk. A no-name drive (a model name such as "SSD 256GB" with no brand) is flagged as an unbranded replacement: such drives often report wrong health values, so their PASS lines prove little, and implausible readings (such as a few minutes per power-on) are called unreliable.
5. **Company and owner locks.** Azure AD, domain, MDM enrolment, Windows Autopilot (a company profile that takes the laptop back over after a reset), management and remote-control software, Absolute / Computrace anti-theft, BIOS password (HP, Dell and Lenovo, needs Administrator), BitLocker, TPM, Secure Boot, local accounts.
6. **Stability history.** The earliest the laptop can be from ("from about 2018 or later": the processor's launch year, so the laptop may be newer; the BIOS date only shows the last BIOS update), when Windows was first installed, and the drive's power-on hours. Then the last 30 days of crashes, blue screens, disk errors and hardware errors, with forced power-offs counted separately from real crashes.
7. **Hardware present.** Wi-Fi, Bluetooth, webcam, audio, fingerprint reader, devices with driver errors. On Windows 10 it says whether the laptop can move to Windows 11 (processor, TPM 2.0, UEFI, RAM, storage). It also says where that copy of Windows 10 gets its security updates, by edition:
   - **Home, Pro, Pro Education, Pro for Workstations:** only if the owner has enrolled in the free consumer Extended Security Updates, until 12 October 2027. Ask the seller; if it is not enrolled, you can enrol it yourself in Settings > Windows Update.
   - **Enterprise, Education, IoT Enterprise:** not covered by the free consumer updates, only by a company's paid licence, which does not come with the laptop. Flagged as a minor issue the seller can fix by reinstalling Windows as Pro.
   - **LTSC:** its own end-of-support dates.
8. **CPU stress test (30 seconds, 90 with `-Full`).** Clock speed and temperature under load, sampled every 2 seconds. On battery it still runs, but the clock result is shown as INFO (not judged), because laptops slow down on battery by design.

At the end the terminal shows the verdict and the top 3 issues. The report shows everything else, including the 5 most important questions to ask the seller, deal-breakers first; any further questions are in the report files.

## How to use it

1. Download this repository (green **Code** button, then **Download ZIP**) and unzip it. Copy the whole folder to a USB stick.
2. At the seller's, plug the **charger** in and plug the USB stick in.
3. Open the folder on the stick and double-click **Run-Check.bat**. Approve the Windows admin prompt (UAC). The check runs in a new window, and the first window closes by itself.
4. Wait. There are no questions. The terminal shows one line per section (OK, ISSUE, PARTLY when something could not be checked, or SKIPPED) and a live counter during the stress test. At the end it shows the verdict and the top 3 issues, and the full report opens in the browser. The terminal window stays open until you press a key.
5. Read the verdict at the top of the report. Then do the **hands-on checks** further down: keyboard, screen, trackpad, ports, speakers and microphone, webcam, hinges, case and swollen battery, fan, charger and BIOS password. Mark each one Works, Problem or Not fitted; the verdict at the top updates as you go. The keyboard and screen tests open right inside the report.
6. Press **Save final report** and save it on the USB stick. It saves a copy of the page with your answers in it. If the browser cannot show a save dialog, the copy goes to the laptop's Downloads folder: copy it to your stick, then delete it there.

The run also leaves three files next to the script: `report-<serial>-<date>.html` (the report, without your hands-on answers), `report-<serial>-<date>.txt` (a summary, then every check line) and `report-<serial>-<date>.json` (every result).

Run it as Administrator for the full results. Without admin rights it skips drive wear and power-on hours, BitLocker, TPM, Secure Boot, the BIOS password and the crash history (event logs). On some laptops the drive's SMART table is missing too; on others it can be read without admin rights.

## Options

Run these from a terminal in the folder:

```
powershell -ExecutionPolicy Bypass -File .\Check-Laptop.ps1 [options]
```

| Option | What it does |
| --- | --- |
| `-Full` | Longer run: 90-second stress test. With `-Verbose` it also lists every SMART row in the terminal (the report files always have the full SMART table). |
| `-SkipSpeedTest` | Skip the disk speed test (if the seller does not allow it). |
| `-SkipStress` | Skip the CPU stress test. |
| `-NoElevate` | Do not ask for admin rights (some checks are skipped). |
| `-OutDir <folder>` | Save the report in this folder. |
| `-NoOpen` | Do not open the HTML report in the browser at the end. |
| `-Verbose` | Print every check in the terminal, not just one line per section. |
| `-FromJson <file>` | Do not run the checks: rebuild the HTML report from a saved `report-*.json` (or a sample) and open it. |

`-Yes` and `-SkipManual` from older versions are still accepted, but they do nothing now: the run never asks questions.

You can pass options to the launcher too, for example `Run-Check.bat -Full`.

## Reading the results

The HTML report puts the verdict first, in large text, then a short "Not checked on this run" list, the deal-breakers, what the seller must fix before you pay, the things to haggle on, up to 5 questions to ask the seller, and key facts (battery, storage, processor and memory, Windows, locks, age). Every result, including the SMART table, is under "Full details". It works offline and makes no internet requests, and it prints the top part on one A4 page.

Tick **Hide identifying details** before you share the report: it hides the serial number and anything that names a previous owner (company server, account and domain names). A report saved with this ticked has those details removed from the file itself.

The verdict is one of four:

- **Walk away.** A deal-breaker was found: a failing drive, recent crashes or blue screens, a company lock (Azure AD, domain, MDM, Autopilot), or no battery.
- **Only if the seller fixes it.** A serious problem the seller can fix before you pay, such as BitLocker switched on, a BIOS password, Absolute anti-theft still active, or remote-management software installed.
- **OK, use this to haggle.** Nothing fatal, but things that lower the value, such as a worn battery, a hard disk instead of an SSD, or a slow drive.
- **Looks good.** The automatic checks found no problems. You still need to do the hands-on checks.

While it runs, the terminal shows one line per section:

- **OK**: everything in that section looks healthy.
- **ISSUE**: at least one problem; the report says what it is and how serious.
- **PARTLY**: no problems found, but some items could not be checked (for example without Administrator, or on battery).
- **SKIPPED**: the section did not run (for example the stress test with `-SkipStress`).

The report's top half marks each item as **Good**, **Haggle**, **Seller must fix**, **Deal-breaker** or **Not checked**. Every single check line, marked as below, is in the report's "Full details", in the .txt file, and in the terminal with `-Verbose`:

- **PASS** means that check looks healthy.
- **WARN** is a minor issue: worth asking about, or a reason to haggle.
- **FAIL** is a serious issue or a deal-breaker. The advice under it says which, and what to do.
- **INFO** is for your information only: something this laptop does not report, a check that needs Administrator, or a stress test run on battery. It never changes the verdict. The terminal ending gives only the count of items that could not be checked; the report lists them under "Not checked on this run".

Some rules of thumb:

- Battery health 80% and above is good, 60 to 80% is fair (ask for a discount or a new battery), under 60% means replace it.
- A SATA drive with any pending or uncorrectable sectors, or "predicts failure", is a no.
- "Power loss / forced off" events are normal on shop display laptops (switched off at closing time). "Crash restarts" are not.
- A laptop joined to a company (Azure AD, domain, MDM) or running remote-management software can be locked. Ask the seller to remove it before you pay.
- An unbranded drive is not a failure in itself, but do not trust its health numbers: ask whether it was replaced and whether it has a warranty.
- Windows 10 laptops can usually run Windows 11 if the CPU is Intel 8th gen / AMD Ryzen 2000 or newer and TPM 2.0 is switched on in the BIOS.

## What it cannot check

It reads the BIOS password state only on HP, Dell and Lenovo, and only as Administrator; on other laptops press F2, F10 or F1 at startup and see. It cannot tell by itself whether the keyboard keys all work, whether the screen has dead pixels, or whether the case is cracked or the battery swollen: that is what the hands-on checks in the report are for.

A freshly reinstalled Windows has an empty event log, so "0 crashes" only means the log is new.

## Test pages

The `tools` folder has two standalone pages that work offline in any browser, and also on GitHub Pages:

- `tools/keyboard-test.html` shows every key and turns it green when you press it.
- `tools/screen-test.html` fills the screen with solid colours so dead pixels and uneven backlight are easy to see.

Open them from the `tools` folder on the stick. The HTML report has both built in.

## Samples

`test\` holds three made-up results files and their HTML reports: `sample-good` (Looks good), `sample-haggle` (worn battery, hard disk, Windows 10) and `sample-walkaway` (Autopilot profile, failing drive). Open the `.html` files to see the report without running a check. After changing the script or `templates\report.html`, rebuild them with:

```
powershell -ExecutionPolicy Bypass -File .\test\make-samples.ps1
```

## Troubleshooting

- **"Running scripts is disabled".** Use **Run-Check.bat**, or the full command above. It starts PowerShell with `-ExecutionPolicy Bypass` for that one run only.
- **Windows SmartScreen warning.** If the files came from a download, right-click each file, choose Properties, and tick **Unblock**. You can also open the script in Notepad and read it first. It is plain text.
- **The results window was closed.** Open the HTML report: `report-<serial>-<date>.html`, next to the script (or in the `-OutDir` folder), with the `.txt` and `.json` beside it. If the script's folder could not be written to, they are in `%TEMP%`.
- **No admin password on the seller's laptop.** Choose No at the admin prompt. The script still runs with fewer checks.
- **Temperature shows n/a.** Some laptops do not expose a temperature sensor to Windows. Feel the chassis and listen to the fan, or use a monitor such as HWiNFO.
- **Drive details missing.** NVMe drives and drives in RAID mode do not expose the SATA SMART table. The script falls back to Windows' own wear and temperature numbers.

## Privacy

The report files contain the laptop's serial number and basic hardware details. They contain no files, passwords, or browsing data. Nothing is sent anywhere: the script and the HTML report work fully offline. While you work through the hands-on checks, the browser keeps your answers for this report only, in case the page is reloaded. They are deleted when you save the final report, and any left behind are deleted after 2 days.

## Requirements

Windows 10 or 11 with the built-in Windows PowerShell 5.1. Nothing to install.

## Contributing

Ideas and fixes are welcome. Useful additions: more SMART attributes for other drive brands, AMD-specific checks, translations, and checks for other brands' management software.

## Licence

MIT. See the `LICENSE` file.
