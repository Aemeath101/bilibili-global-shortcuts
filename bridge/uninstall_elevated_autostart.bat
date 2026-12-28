@echo off
chcp 65001 >nul
title Bilibili Lite Shortcuts Bridge - Uninstall Elevated Autostart
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall_elevated_autostart.ps1" -Pause
if errorlevel 1 pause