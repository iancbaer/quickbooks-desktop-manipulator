@echo off
rem Runs QBD Bridge under Windows PowerShell 5.1.
rem Set QBD_BRIDGE_X86=1 for an older 32-bit QuickBooks, so the process matches it.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if "%QBD_BRIDGE_X86%"=="1" set "PS=%SystemRoot%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0qbd.ps1" %*
exit /b %ERRORLEVEL%
