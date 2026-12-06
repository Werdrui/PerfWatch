@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0PerfWatch.ps1" -Mode Rapport
pause
