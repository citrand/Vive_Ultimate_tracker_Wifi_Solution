@echo off
rem Read-only: the settings of the tracker connected by USB (ADB).
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action TrackerInfo %*
pause
