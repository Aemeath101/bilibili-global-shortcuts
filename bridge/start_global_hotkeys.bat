@echo off
chcp 65001 >nul
title Bilibili Lite Shortcuts Bridge
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0global_hotkeys.ps1"
if errorlevel 1 pause