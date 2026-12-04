@echo off
rem Turn off every tracker connected to the running service.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action PowerOff -Target all %*
pause
