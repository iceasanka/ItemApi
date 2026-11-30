@echo off
rem Makes the production release zip of the WhatsApp sender, with node_modules and Chrome (nothing to download there):
rem   ..\..\Releases\WhatsAppSender-<date>_<time>.zip      (another folder: make-release.bat "E:\Some folder")
rem Only the files named below are copied. The WhatsApp login (.wwebjs_auth) is NEVER in it - the zip is checked too.
rem The sender may stay running. No window to close at the end: set NOPAUSE=1 first.
setlocal DisableDelayedExpansion
cd /d "%~dp0"
set "SRC=%CD%"
set "TAR=%SystemRoot%\System32\tar.exe"
set "STAGE="
set "ZIP="

set "REL=%~1"
if not defined REL set "REL=%SRC%\..\..\Releases"
for %%I in ("%REL%") do set "REL=%%~fI"

echo [1/5] Checking...
where node >nul 2>&1
if errorlevel 1 ( echo Node.js is not installed. & goto fail )
if not exist "%TAR%" ( echo %TAR% not found - Windows 10 / Server 2019 or newer is needed to make the zip. & goto fail )
for %%F in (server.js service.js package.json package-lock.json .puppeteerrc.cjs install-service.bat start-service.bat stop-service.bat uninstall-service.bat) do (
  if not exist "%SRC%\%%F" ( echo %%F is missing. & goto fail )
)
node --check server.js
if errorlevel 1 ( echo server.js has an error. & goto fail )
node --check service.js
if errorlevel 1 ( echo service.js has an error. & goto fail )
rem the installed packages must be the ones package.json asks for
call npm ls --omit=dev >nul 2>&1
if errorlevel 1 ( echo node_modules does not match package.json - run "npm install" here first ^("npm ls" shows why^). & goto fail )
rem Chrome must be in .cache here, in the version this puppeteer starts
node -e "const p=require('puppeteer').executablePath();process.exit(p.toLowerCase().startsWith(require('path').join(process.cwd(),'.cache').toLowerCase())&&require('fs').existsSync(p)?0:1)"
if errorlevel 1 ( echo The right Chrome is not in .cache\puppeteer - run "npx puppeteer browsers install chrome" here first. & goto fail )

for /f %%T in ('powershell -NoProfile -Command "Get-Date -Format yyyy-MM-dd_HHmmss"') do set "STAMP=%%T"
if not defined STAMP ( echo The date could not be read. & goto fail )
if exist "%REL%\_stage-%STAMP%" ( echo Run it again in a second. & goto fail )
if exist "%REL%\WhatsAppSender-%STAMP%.zip" ( echo Run it again in a second. & goto fail )
set "STAGE=%REL%\_stage-%STAMP%"
set "ZIP=%REL%\WhatsAppSender-%STAMP%.zip"

echo [2/5] Copying the program...
mkdir "%STAGE%\WhatsAppSender"
if errorlevel 1 ( echo %STAGE% could not be made. & goto fail )
for %%F in (server.js service.js package.json package-lock.json .puppeteerrc.cjs install-service.bat start-service.bat stop-service.bat uninstall-service.bat) do (
  copy /y "%SRC%\%%F" "%STAGE%\WhatsAppSender\" >nul
  if errorlevel 1 ( echo %%F was not copied. & goto fail )
)

echo [3/5] Copying node_modules and Chrome...
robocopy "%SRC%\node_modules" "%STAGE%\WhatsAppSender\node_modules" /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP >nul
if errorlevel 8 ( echo node_modules was not copied. & goto fail )
robocopy "%SRC%\.cache\puppeteer" "%STAGE%\WhatsAppSender\.cache\puppeteer" /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP >nul
if errorlevel 8 ( echo Chrome was not copied. & goto fail )

echo [4/5] Making the zip (a minute or two)...
"%TAR%" -a -c -f "%ZIP%" -C "%STAGE%" WhatsAppSender
if errorlevel 1 ( echo The zip was not made. & goto fail )

echo [5/5] Checking the zip...
"%TAR%" -t -f "%ZIP%" > "%STAGE%\list.txt"
if errorlevel 1 ( echo The zip can't be read. & goto fail )
rem findstr: 0 = found, 1 = not found, 2 = an error. Only 1 is good here.
findstr /i /l /c:".wwebjs_auth" /c:".wwebjs_cache" /c:"WhatsAppSender/daemon/" /c:"WhatsAppSender/logs/" "%STAGE%\list.txt" >nul
if not errorlevel 1 ( echo STOP: login or log files are in the zip. & goto fail )
if errorlevel 2 ( echo The zip could not be checked. & goto fail )
for %%F in (WhatsAppSender/server.js WhatsAppSender/service.js WhatsAppSender/.puppeteerrc.cjs WhatsAppSender/node_modules/whatsapp-web.js/package.json WhatsAppSender/node_modules/node-windows/package.json) do (
  findstr /x /l /c:"%%F" "%STAGE%\list.txt" >nul
  if errorlevel 1 ( echo %%F is not in the zip. & goto fail )
)
findstr /e /l /c:"/chrome.exe" "%STAGE%\list.txt" >nul
if errorlevel 1 ( echo Chrome is not in the zip. & goto fail )

rmdir /s /q "%STAGE%"
echo.
echo Done: %ZIP%
for %%I in ("%ZIP%") do echo Size: %%~zI bytes
echo SHA256:
certutil -hashfile "%ZIP%" SHA256 | findstr /v /i "hash CertUtil"
echo.
echo First install on the server: extract it (not in the IIS folder), then in a Command Prompt as administrator,
echo in that folder: node service.js install       Then scan http://localhost:3005/qr with the shop phone.
echo Update: stop-service.bat, copy the new files, start-service.bat. KEEP .wwebjs_auth and daemon on the server.
if not defined NOPAUSE pause
exit /b 0

:fail
rem only what this run made is removed (both names are set only after checking they did not exist)
if defined ZIP if exist "%ZIP%" del /q "%ZIP%"
if defined STAGE if exist "%STAGE%" rmdir /s /q "%STAGE%"
echo.
echo NO RELEASE WAS MADE.
if not defined NOPAUSE pause
exit /b 1
