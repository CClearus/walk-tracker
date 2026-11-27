@echo off
rem RUNO: test on this PC, or put it live (cloud server + GitHub).
setlocal
cd /d "%~dp0"

:menu
echo.
echo  ===== RUNO =====
echo   1  Test on this PC   - local server + phone preview
echo   2  Put it live       - deploy cloud server, then push to GitHub
echo   3  Quit
echo.
set "choice="
set /p "choice=Choose 1, 2 or 3: "
if "%choice%"=="1" goto test
if "%choice%"=="2" goto publish
if "%choice%"=="3" exit /b 0
goto menu

rem ---------------------------------------------------------------------------
:test
where python >nul 2>nul
if errorlevel 1 echo Python is not installed. Get it from https://www.python.org& pause& exit /b 1
netstat -ano | find ":8765 " | find "LISTENING" >nul
if not errorlevel 1 echo The local server is already running.& goto open
start "RUNO local server - close this window to stop it" python -u pc\server.py
timeout /t 2 >nul
:open
start "" http://localhost:8765/preview
echo.
echo Preview opened in your browser: http://localhost:8765/preview
echo Test accounts are saved in pc\walks\accounts.json - never uploaded to GitHub.
echo To stop the server, close the "RUNO local server" window.
pause
exit /b 0

rem ---------------------------------------------------------------------------
:publish
where git >nul 2>nul
if errorlevel 1 echo Git is not installed.& pause& exit /b 1
where npx >nul 2>nul
if errorlevel 1 echo Node.js is not installed. Get it from https://nodejs.org& pause& exit /b 1
echo.
echo Changed files:
git status --short
echo.
set "ok="
set /p "ok=Deploy the cloud server and push these changes to GitHub? [y/n]: "
if /i not "%ok%"=="y" echo Cancelled.& pause& exit /b 0

echo.
echo [1/2] Deploying the cloud server...
pushd cloud
if not exist node_modules call npm install --no-audit --no-fund
call npx wrangler deploy
if errorlevel 1 goto deployfail
popd

echo.
echo [2/2] Pushing to GitHub...
git add -A
git diff --cached --quiet
if not errorlevel 1 echo No new changes to commit.& goto push
set "msg="
set /p "msg=Describe this update - Enter = Update RUNO: "
if "%msg%"=="" set "msg=Update RUNO"
git commit -q -m "%msg%"
:push
git push
if errorlevel 1 echo.& echo Push failed. Check your internet or GitHub login, then run this again.& pause& exit /b 1
echo.
echo Done. The site updates in about a minute: https://cclearus.github.io/walk-tracker/
pause
exit /b 0

:deployfail
popd
echo.
echo Deploy failed. If it says you are not logged in, run cloud\login.bat, click Allow, then try again.
echo Nothing was pushed to GitHub.
pause
exit /b 1
