@echo off
rem Build the Walk Tracker watch app for the Venu 4 41mm:
rem   bin\WalkTracker.prg  = copy straight onto the watch over USB (sideload, no store)
rem   bin\WalkTracker.iq   = upload to the Connect IQ store (beta)
setlocal
cd /d "%~dp0"

rem --- Garmin SDK (installed with the Connect IQ SDK Manager) ---
set "CFG=%APPDATA%\Garmin\ConnectIQ\current-sdk.cfg"
if not exist "%CFG%" (
  echo The Garmin SDK is not installed.
  echo Install the Connect IQ SDK Manager from https://developer.garmin.com/connect-iq/sdk/
  echo sign in, download the latest SDK, press "Use this SDK", and download the device "Venu 4 41mm".
  pause & exit /b 1
)
for /f "usebackq delims=" %%i in ("%CFG%") do set "SDK=%%i"

rem --- Java 17 (the SDK does not run on the older Java 8) ---
for /d %%j in ("%ProgramFiles%\Eclipse Adoptium\jdk-17*") do set "PATH=%%j\bin;%PATH%"

rem --- Developer key and private settings ---
set "KEY=%USERPROFILE%\.garmin\developer_key.der"
if not exist "%KEY%" (echo Missing developer key: %KEY% & pause & exit /b 1)
if not exist resources\properties\properties.xml (
  echo Missing resources\properties\properties.xml - copy properties.example.xml and fill in the server address and key.
  pause & exit /b 1
)
if not exist bin mkdir bin

echo [1/2] Building bin\WalkTracker.prg  (USB sideload)...
call "%SDK%bin\monkeyc.bat" -f monkey.jungle -d venu441mm -r -o bin\WalkTracker.prg -y "%KEY%" -w
if errorlevel 1 (echo Build failed. & pause & exit /b 1)

echo [2/2] Building bin\WalkTracker.iq   (Connect IQ store)...
call "%SDK%bin\monkeyc.bat" -f monkey.jungle -e -r -o bin\WalkTracker.iq -y "%KEY%" -w
if errorlevel 1 (echo Store package failed. & pause & exit /b 1)

echo.
echo Done:
echo   bin\WalkTracker.prg  - USB: plug in the watch, copy this file into  Venu 4 \ Internal Storage \ GARMIN \ APPS
echo   bin\WalkTracker.iq   - store: upload at https://apps.garmin.com/developer/
echo See GARMIN-TEST.md for the steps.
start "" bin
pause
