@echo off
setlocal DisableDelayedExpansion
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Upload-GitHub.ps1"
set "UPLOAD_EXIT=%ERRORLEVEL%"
pause
exit /b %UPLOAD_EXIT%
