@echo off
rem Gives the PC server a free public HTTPS address (Cloudflare quick tunnel, no account needed).
rem Look for the line  https://<random-words>.trycloudflare.com  below:
rem   - open it on your phone (phone GPS needs https; Garmin mode works too)
rem   - or put it in the web app's Garmin status bar / ?server=... when using GitHub Pages
rem   - or put it in SERVER_URL (source\Session.mc) for the real watch
rem The address changes every time you start this. Anyone with the address can see your walks.
rem Keep this window and the "Walk Tracker server" window open.
cd /d "%~dp0"
netstat -ano | find ":8765 " | find "LISTENING" >nul || start "Walk Tracker server" python -u pc\server.py
cloudflared tunnel --no-autoupdate --url http://localhost:8765
