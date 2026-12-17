@echo off
rem Starts the IrFood IIS site (ItemApi, port 5000) and its app pool after a deploy,
rem then calls the site once so the app loads now and any startup error shows here.
rem irweb (expo-app, port 3000) is not touched.
setlocal

set "SITE=IrFood"
set "URL=http://localhost:5000/"
set "PATH=%windir%\system32\inetsrv;%PATH%"

net session >nul 2>&1
if errorlevel 1 (
  echo Asking for Administrator rights...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

if not exist "%windir%\system32\inetsrv\appcmd.exe" (
  echo IIS appcmd.exe was not found - is IIS installed on this machine?
  pause & exit /b 1
)

set "POOL="
for /f "delims=" %%P in ('appcmd list app "%SITE%/" /text:applicationPool') do set "POOL=%%P"
if not defined POOL (
  echo IIS site "%SITE%" was not found.
  pause & exit /b 1
)

rem The pool must be running before the site, otherwise the site answers 503.
set "STATE="
for /f %%S in ('appcmd list apppool "%POOL%" /text:state') do set "STATE=%%S"
if /i "%STATE%"=="Started" (
  echo App pool "%POOL%" is already running.
) else (
  echo Starting app pool "%POOL%"...
  appcmd start apppool /apppool.name:"%POOL%"
)

set "STATE="
for /f %%S in ('appcmd list site "%SITE%" /text:state') do set "STATE=%%S"
if /i "%STATE%"=="Started" (
  echo Site "%SITE%" is already running.
) else (
  echo Starting site "%SITE%"...
  appcmd start site /site.name:"%SITE%"
)

echo.
echo Loading the app (first call can take a few seconds)...
powershell -NoProfile -Command "$q = [Net.WebRequest]::Create('%URL%'); $q.AllowAutoRedirect = $false; $q.Timeout = 120000; $r = $null; try { $r = $q.GetResponse() } catch { $e = $_.Exception; if ($e.InnerException) { $e = $e.InnerException }; $r = $e.Response; if (-not $r) { Write-Host ('No answer from %URL% : ' + $e.Message); exit 1 } }; $c = [int]$r.StatusCode; $r.Close(); if ($c -ge 500) { Write-Host ('The app answered HTTP ' + $c + ' - it may have failed to start. See Event Viewer - Windows Logs - Application.'); exit 1 } else { Write-Host ('IrFood is RUNNING (HTTP ' + $c + ').'); exit 0 }"
pause
