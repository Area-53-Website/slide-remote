@echo off
title Slide Remote DEMO - keep this window open
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\SlideRemote.ps1" -Demo %*
if errorlevel 1 (
  echo.
  echo Slide Remote stopped because of the problem shown above.
  pause
)
