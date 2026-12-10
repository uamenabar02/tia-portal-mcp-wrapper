@echo off
setlocal
rem Double-click installer for the TIA Portal MCP server.
rem Passes any arguments through to install.ps1.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
set RC=%ERRORLEVEL%

echo.
if not "%RC%"=="0" (
  echo Installer finished with errors ^(exit %RC%^).
) else (
  echo Installer finished successfully.
)
echo.
pause
exit /b %RC%
