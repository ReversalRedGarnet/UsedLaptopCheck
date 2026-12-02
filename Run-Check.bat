@echo off
title Used Laptop Check
cd /d "%~dp0"
echo Starting the used-laptop check...
echo Approve the Windows admin prompt (UAC) when it appears.
echo The results open in a NEW window - you can close this one afterwards.
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Check-Laptop.ps1" %*
echo.
pause
