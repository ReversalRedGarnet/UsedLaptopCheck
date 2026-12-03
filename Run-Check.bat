@echo off
title Used Laptop Check
cd /d "%~dp0"
echo Starting the used-laptop check...
echo Approve the Windows admin prompt (UAC) when it appears.
echo The check runs in a NEW window and this one closes by itself.
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Check-Laptop.ps1" %*
rem 99 = the script restarted itself as Administrator in a new window: close this launcher.
if "%ERRORLEVEL%"=="99" exit /b 0
rem Otherwise the check ran right here (admin prompt declined, or -NoElevate): keep the results on screen.
echo Press any key to close this window.
pause >nul
