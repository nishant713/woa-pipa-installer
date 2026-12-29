@echo off
setlocal
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo [ERROR] Please right-click Install-Drivers.cmd and choose "Run as administrator".
    pause
    exit /b 1
)
if "%~1"=="" (
    echo Usage: Install-Drivers.cmd ^<WindowsDrive:^> [extra Install-Drivers.ps1 args]
    echo Example: Install-Drivers.cmd F: -Esp S: -Firmware C:\pipa-work\firmware
    pause
    exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Drivers.ps1" -Windows %*
set "RC=%errorlevel%"
if %RC% neq 0 (
    echo.
    echo [FAILED] Install-Drivers exited with code %RC%. See logs in C:\pipa-work\logs\.
) else (
    echo.
    echo [OK] Offline driver installation completed.
)
pause
exit /b %RC%
