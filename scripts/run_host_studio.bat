@echo off
setlocal
set "PYTHONDONTWRITEBYTECODE=1"
set "STUDIO_PYTHON=%LOCALAPPDATA%\MES50HP-Stitch\venv\Scripts\pythonw.exe"
if not exist "%STUDIO_PYTHON%" (
    echo First-time setup is required for MES50HP Host Studio.
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup_host_env.ps1"
    if errorlevel 1 (
        pause
        exit /b 1
    )
)
start "" "%STUDIO_PYTHON%" -B "%~dp0pc_host_gui.py" %*
