@echo off
title Slide Remote - allow phones to connect
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\AllowPhones.ps1"
