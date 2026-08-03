@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0azure-deploy.ps1"
exit /b %ERRORLEVEL%
