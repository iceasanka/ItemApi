@echo off
rem Stops the IrFood IIS site (ItemApi, port 5000) AND its app pool, then waits until the
rem worker process has exited so the DLLs are no longer locked.
rem Run this before you copy a new build into the IrFood folder. Start it again with start-irfood.bat.
rem irweb (expo-app, port 3000) is not touched - it can be deployed while running.
setlocal

set "SITE=IrFood"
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

rem Safety check: if irweb or another site shares this app pool, stopping the pool stops it too.
set /a USERS=0
for /f %%A in ('appcmd list app /apppool.name:"%POOL%"') do set /a USERS+=1
if %USERS% GTR 1 (
  echo WARNING: app pool "%POOL%" is shared with other sites:
  appcmd list app /apppool.name:"%POOL%"
  echo Stopping the pool will stop all of them.
  choice /m "Continue"
  if errorlevel 2 exit /b 1
)

set "STATE="
for /f %%S in ('appcmd list site "%SITE%" /text:state') do set "STATE=%%S"
if /i "%STATE%"=="Started" (
  echo Stopping site "%SITE%"...
  appcmd stop site /site.name:"%SITE%"
) else (
  echo Site "%SITE%" is already stopped.
)

set "STATE="
for /f %%S in ('appcmd list apppool "%POOL%" /text:state') do set "STATE=%%S"
if /i "%STATE%"=="Started" (
  echo Stopping app pool "%POOL%"...
  appcmd stop apppool /apppool.name:"%POOL%"
) else (
  echo App pool "%POOL%" is already stopped.
)

echo Waiting for the worker process to exit...
set /a WAITED=0
:waitloop
set "WP="
for /f "delims=" %%W in ('appcmd list wp /apppool.name:"%POOL%" ^| findstr /b /c:"WP "') do set "WP=%%W"
if not defined WP goto stopped
if %WAITED% GEQ 60 goto stillrunning
timeout /t 1 /nobreak >nul
set /a WAITED+=1
goto waitloop

:stillrunning
echo.
echo The worker process is still running after 60 seconds:
echo   %WP%
echo Files may still be locked. Wait a little and run this again, or end that w3wp.exe in Task Manager.
pause & exit /b 1

:stopped
set "FOLDER="
for /f "delims=" %%F in ('appcmd list vdir "%SITE%/" /text:physicalPath') do set "FOLDER=%%F"
echo.
echo IrFood is STOPPED. Copy the new build into:
echo   %FOLDER%
echo then run start-irfood.bat.
pause
