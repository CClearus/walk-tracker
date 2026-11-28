@echo off
rem Venu 4 41mm simulator: build the watch app and run it in Garmin's Connect IQ simulator.
rem The simulated watch talks to the same cloud server as the real watch (resources\properties\properties.xml),
rem so the RUNO website sees it exactly like the real one.
setlocal
cd /d "%~dp0"

set "CFG=%APPDATA%\Garmin\ConnectIQ\current-sdk.cfg"
if not exist "%CFG%" (echo Garmin SDK not installed - see GARMIN-TEST.md part A. & pause & exit /b 1)
for /f "usebackq delims=" %%i in ("%CFG%") do set "SDK=%%i"
rem the SDK needs Java 17 (the older Java 8 doesn't work)
for /d %%j in ("%ProgramFiles%\Eclipse Adoptium\jdk-17*") do set "PATH=%%j\bin;%PATH%"
if not exist bin mkdir bin

echo Building the watch app...
call "%SDK%bin\monkeyc.bat" -f monkey.jungle -d venu441mm -o bin\WatchApp.prg -y "%USERPROFILE%\.garmin\developer_key.der" -w
if errorlevel 1 (echo Build failed. & pause & exit /b 1)

echo Starting the simulator...
tasklist /fi "imagename eq simulator.exe" | find /i "simulator.exe" >nul || (start "" "%SDK%bin\simulator.exe" & timeout /t 6 >nul)
call "%SDK%bin\monkeydo.bat" bin\WatchApp.prg venu441mm
