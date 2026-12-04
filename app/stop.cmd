@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action StopService %*
pause
