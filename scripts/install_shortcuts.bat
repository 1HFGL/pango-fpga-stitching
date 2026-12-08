@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_shortcuts.ps1" %*
if errorlevel 1 (
    echo Shortcut setup failed. Please read the error above.
    pause
    exit /b 1
)
echo Done.
pause
