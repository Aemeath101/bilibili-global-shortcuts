@echo off
chcp 65001 >nul
title Bilibili Lite Shortcuts Bridge - Stop
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0stop_global_hotkeys.ps1"
if errorlevel 1 pause
