@echo off
rem Stop the service, then start.cmd.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1" -Action StopService %* && call "%~dp0start.cmd" %* || if not defined UTK_NO_PAUSE pause
