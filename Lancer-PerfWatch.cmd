@echo off
rem Ouvre le menu PerfWatch
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0PerfWatch.ps1" %*
