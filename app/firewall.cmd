@echo off
rem Allow the tracker ports in Windows Firewall. This needs Administrator: when not elevated,
rem it asks Windows (UAC) to run itself again as Administrator.
net session >nul 2>&1
if not errorlevel 1 goto elevated
if not "%~1"=="" (
    echo Run this from an Administrator command prompt to pass arguments: %*
    pause
    exit /b 1
)
powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:elevated
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action Firewall %*
pause
