@echo off
rem Stops and removes the "WhatsApp Sender" Windows service. The WhatsApp login (.wwebjs_auth) is kept.
setlocal
cd /d "%~dp0"

net session >nul 2>&1
if errorlevel 1 (
  echo Asking for Administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

net stop whatsappsender.exe >nul 2>&1
node service.js uninstall
echo.
pause
