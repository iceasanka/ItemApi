@echo off
rem Installs the WhatsApp sender as a Windows service ("WhatsApp Sender") and starts it.
rem Needs Node.js. Asks for Administrator rights by itself.
setlocal
cd /d "%~dp0"

net session >nul 2>&1
if errorlevel 1 (
  echo Asking for Administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

where node >nul 2>&1
if errorlevel 1 (
  echo Node.js is not installed. Install it from https://nodejs.org and run this again.
  pause & exit /b 1
)

rem the console version (npm start) must not be running - it holds the same WhatsApp login and port 3005
netstat -ano | findstr /r /c:"127.0.0.1:3005 .*LISTENING" >nul
if not errorlevel 1 (
  echo Something is already running on port 3005 - close the "npm start" window first, then run this again.
  pause & exit /b 1
)

echo [1/3] Installing packages...
call npm install --no-audit --no-fund
if errorlevel 1 ( echo npm install failed. & pause & exit /b 1 )

echo [2/3] Downloading Chrome into .cache\puppeteer (only the first time)...
call npx --yes puppeteer browsers install chrome
if errorlevel 1 ( echo Chrome download failed. & pause & exit /b 1 )

echo [3/3] Installing the service...
node service.js install
if errorlevel 1 ( pause & exit /b 1 )

echo.
echo Done. The service starts with Windows.
echo First time: open http://localhost:3005/qr and scan it with the shop phone
echo (WhatsApp ^> Linked devices ^> Link a device). Status: http://localhost:3005/status
pause
