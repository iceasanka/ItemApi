@echo off
rem Starts the "WhatsApp Sender" Windows service (install it first with install-service.bat).
setlocal

net session >nul 2>&1
if errorlevel 1 (
  echo Asking for Administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

sc query whatsappsender.exe >nul 2>&1
if errorlevel 1 (
  echo The service is not installed - run install-service.bat first.
  pause & exit /b 1
)

net start whatsappsender.exe
echo Status: http://localhost:3005/status   Login QR: http://localhost:3005/qr
echo (WhatsApp Web takes up to a minute to be ready after a start.)
pause
