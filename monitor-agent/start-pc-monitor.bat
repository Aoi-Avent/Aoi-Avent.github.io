@echo off
setlocal
cd /d "%~dp0"
title Aoi PC Monitor Agent
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0pc-monitor-agent.ps1" %*
if errorlevel 1 (
  echo.
  echo Agent exited with an error. See the message above.
  pause
)
endlocal
