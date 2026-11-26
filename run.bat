@echo off
rem Build the watch app, start the PC server + simulator, and run the app (Venu 4 41mm)
setlocal
cd /d "%~dp0"
for /f "usebackq delims=" %%i in ("%APPDATA%\Garmin\ConnectIQ\current-sdk.cfg") do set "SDK=%%i"
if not exist bin mkdir bin
call "%SDK%bin\monkeyc.bat" -f monkey.jungle -d venu441mm -o bin\WatchApp.prg -y "%USERPROFILE%\.garmin\developer_key.der" -w || (pause & exit /b 1)

rem PC server (receives walks, serves http://localhost:8765). --lan = phone on same Wi-Fi can open it too;
rem the server window prints the address for the phone.
netstat -ano | find ":8765 " | find "LISTENING" >nul || (start "Walk Tracker server" python -u pc\server.py --lan & start "" http://localhost:8765/preview)

tasklist /fi "imagename eq simulator.exe" | find /i "simulator.exe" >nul || (start "" "%SDK%bin\simulator.exe" & timeout /t 5 >nul)
call "%SDK%bin\monkeydo.bat" bin\WatchApp.prg venu441mm
