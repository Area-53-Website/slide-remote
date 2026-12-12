@echo off
title Slide Remote - keep this window open while presenting
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\SlideRemote.ps1" %*
if errorlevel 1 (
  echo.
  echo Slide Remote stopped because of the problem shown above.
  pause
)
