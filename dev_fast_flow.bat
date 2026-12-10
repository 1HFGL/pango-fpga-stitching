@echo off
setlocal
set "PS1=%~dp0dev_fast_flow.ps1"
if "%~1"=="" goto menu
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" %*
exit /b %ERRORLEVEL%
:menu
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -Action menu
set "RC=%ERRORLEVEL%"
echo.
pause
exit /b %RC%
