@echo off
rem The trackers connected to the running service.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action Devices %*
pause
