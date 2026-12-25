@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0minecraft-backup.ps1" Uninstall
pause
