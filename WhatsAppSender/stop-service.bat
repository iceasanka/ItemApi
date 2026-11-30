@echo off
rem Stops the "WhatsApp Sender" Windows service. It starts again with Windows (or start-service.bat).
setlocal

net session >nul 2>&1
if errorlevel 1 (
  echo Asking for Administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

net stop whatsappsender.exe
pause
