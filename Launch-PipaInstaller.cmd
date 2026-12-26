@echo off
setlocal
title Xiaomi Pad 6 (pipa) - Windows 11 One-Click Installer

:: Check for Administrator privileges and auto-elevate via UAC if needed
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting Administrator privileges...
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

:: Unblock downloaded scripts so ExecutionPolicy never stalls on Zone.Identifier
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Get-ChildItem -LiteralPath '%~dp0' -Recurse -Include *.ps1,*.cmd | Unblock-File -ErrorAction SilentlyContinue" >nul 2>&1

:: Launch the WPF GUI (STA mode required for WPF)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0PipaInstaller.ps1"
exit /b 0
