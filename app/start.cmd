@echo off
setlocal
rem Build the SteamVR driver if needed, start the service (it registers the driver), show status.
rem Extra arguments go to every step, e.g. "start.cmd -DebugLog".
set APP=powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0UTK-WiFiOnly-App.ps1"
%APP% -Action BuildDriver %* && %APP% -Action StartService -StopViveTrackerServer %* && %APP% -Action Status %*
if not defined UTK_NO_PAUSE pause
